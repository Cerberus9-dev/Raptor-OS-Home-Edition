slint::include_modules!();

mod profile_import;
mod provider_auth;
mod token_store;
mod web_signin;
mod ytmusic;
mod local_artwork;
mod search_text;

/// A token needs a refresh when its receipt time is unknown or when it will
/// expire within the next 60 seconds. Keeping this decision pure makes the
/// expiry boundary testable without touching the OS credential store.
fn token_refresh_required(saved_at_unix: u64, expires_in: u64, now_unix: u64) -> bool {
    if saved_at_unix == 0 {
        return true;
    }
    let expires_at = saved_at_unix.saturating_add(expires_in);
    now_unix.saturating_add(60) >= expires_at
}

fn required_refresh_token(bundle: &token_store::StoredTokenBundle) -> Result<&str, String> {
    bundle.tokens.refresh_token.as_deref()
        .map(str::trim)
        .filter(|token| !token.is_empty())
        .ok_or_else(|| "The saved access token has expired; disconnect and reconnect this account".to_string())
}

fn refresh_provider_tokens_if_needed(
    provider: provider_auth::OAuthProvider,
    provider_key: &str,
    bundle: token_store::StoredTokenBundle,
) -> Result<(), String> {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default().as_secs();
    if !token_refresh_required(bundle.saved_at_unix, bundle.tokens.expires_in, now) {
        return Ok(());
    }
    let refresh_token = required_refresh_token(&bundle)?;
    let mut refreshed = provider_auth::refresh_access_token(provider, refresh_token)?;
    // A provider may omit a replacement refresh token during rotation. Keep
    // the previous one so a later refresh still has credentials to use.
    if refreshed.refresh_token.is_none() {
        refreshed.refresh_token = Some(refresh_token.to_owned());
    }
    token_store::save_tokens(provider_key, &refreshed)?;
    Ok(())
}

fn restore_provider_connections(ui: slint::Weak<MainWindow>) {
    std::thread::spawn(move || {
        // Spotify and the YouTube playlist import keep OAuth grants in the
        // credential store. YouTube search and playback stay keyless, and
        // YouTube Music keeps its own cookie session instead.
        let providers = [
            ("Spotify", "spotify", provider_auth::OAuthProvider::Spotify),
            ("YouTube", "youtube", provider_auth::OAuthProvider::YoutubeData),
        ];
        let mut connected = Vec::new();
        let mut needs_attention = Vec::new();
        for (label, key, provider) in providers {
            if let Ok(bundle) = token_store::load_token_bundle(key) {
                match refresh_provider_tokens_if_needed(provider, key, bundle) {
                    Ok(()) => connected.push(label),
                    Err(error) => needs_attention.push(format!("{label}: {error}")),
                }
            }
        }
        // YouTube Music keeps its session in a private cookie file rather than
        // the OS credential store; it is still a connected account.
        if let Ok(path) = web_signin::youtube_cookie_file_path() {
            if web_signin::has_youtube_cookie_file(&path) {
                connected.push("YouTube Music");
            }
        }
        let mut status = if connected.is_empty() {
            "No active music-service connections".to_string()
        } else {
            format!("Connected accounts: {}", connected.join(", "))
        };
        if !needs_attention.is_empty() {
            status.push_str(&format!(" · {}", needs_attention.join(" · ")));
        }
        let _ = slint::invoke_from_event_loop(move || {
            if let Some(ui) = ui.upgrade() {
                ui.set_provider_connection_status(status.into());
            }
        });
    });
}

fn start_provider_connection(
    provider: provider_auth::OAuthProvider,
    ui: slint::Weak<MainWindow>,
    db: Arc<Mutex<LibraryDatabase>>,
) {
    std::thread::spawn(move || {
        let provider_key = match provider {
            provider_auth::OAuthProvider::Spotify => "spotify",
            provider_auth::OAuthProvider::YoutubeData => "youtube",
        };
        let result = (|| -> Result<String, String> {
            let tokens = match provider {
                provider_auth::OAuthProvider::Spotify => {
                    // Spotify's public web client rejects a loopback redirect.
                    // Sign in against its real web player in a Raptor Music window
                    // and use the non-anonymous session that page obtains.
                    let session = web_signin::spotify_web_login()?;
                    let now = std::time::SystemTime::now()
                        .duration_since(std::time::SystemTime::UNIX_EPOCH)
                        .unwrap_or_default().as_secs();
                    let tokens = provider_auth::OAuthTokenResponse {
                        access_token: session.access_token,
                        token_type: "Bearer".into(),
                        expires_in: session.expires_at_unix.saturating_sub(now).max(60),
                        refresh_token: None,
                        scope: Some("web-player".into()),
                        id_token: None,
                    };
                    token_store::save_tokens(provider_key, &tokens)?;
                    tokens
                }
                provider_auth::OAuthProvider::YoutubeData => {
                    // Google blocks its login page inside embedded web views,
                    // so the YouTube import opens the real browser and receives
                    // the redirect on a loopback port.
                    let tokens = provider_auth::youtube_data_web_login()?;
                    token_store::save_tokens(provider_key, &tokens)?;
                    tokens
                }
            };
            let mut provider_warnings = Vec::new();
            // A web-player token can be valid for playback and public
            // library reads while /v1/me is unavailable. Do not throw
            // away a successful sign-in over the profile name; keep
            // the account and report the endpoint that failed.
            let provider_profile = match provider_auth::fetch_provider_profile(provider, &tokens.access_token) {
                Ok(profile) => profile,
                Err(error) if provider == provider_auth::OAuthProvider::Spotify => {
                    provider_warnings.push(format!("Spotify profile lookup failed: {error}"));
                    provider_auth::ProviderProfile {
                        provider: "spotify".into(),
                        id: "spotify-web".into(),
                        display_name: "Spotify account".into(),
                        avatar_url: None,
                    }
                }
                Err(error) => return Err(error),
            };
            // Playlists are the whole YouTube import, so a quota or permission
            // failure must fail the connection instead of reporting an empty
            // import. Spotify also imports saved tracks and artists, so its
            // playlist section stays optional.
            let provider_playlists = match provider {
                provider_auth::OAuthProvider::Spotify => {
                    provider_auth::collect_optional_provider_section(
                        "Playlists",
                        provider_auth::fetch_provider_playlists(provider, &tokens.access_token),
                        &mut provider_warnings,
                    )
                }
                provider_auth::OAuthProvider::YoutubeData => {
                    provider_auth::fetch_provider_playlists(provider, &tokens.access_token)?
                }
            };
            let mut imported = profile_import::ImportedProfile {
                source: match provider {
                    provider_auth::OAuthProvider::YoutubeData => "YouTube Data API account".into(),
                    provider_auth::OAuthProvider::Spotify => "Spotify account".into(),
                },
                display_name: Some(provider_profile.display_name.clone()),
                username: Some(provider_profile.id.clone()),
                avatar_url: provider_profile.avatar_url.clone(),
                ..profile_import::ImportedProfile::default()
            };
            if provider == provider_auth::OAuthProvider::Spotify {
                let extras = provider_auth::fetch_spotify_profile_extras(&tokens.access_token);
                provider_warnings.extend(extras.warnings);
                imported.saved_tracks = extras.saved_tracks.into_iter().map(|track| {
                    profile_import::ImportedTrack {
                        source_id: Some(track.id),
                        title: track.title,
                        artist: track.artist,
                        album: track.album,
                        artwork_url: track.artwork_url,
                        duration_secs: track.duration_secs,
                    }
                }).collect();
                imported.followed_artists = extras.followed_artists.into_iter().map(|artist| {
                    profile_import::ImportedArtist {
                        source_id: Some(artist.id),
                        name: artist.name,
                    }
                }).collect();
                imported.listening_history = extras.listening_history.into_iter().map(|listen| {
                    profile_import::ImportedListen {
                        track: profile_import::ImportedTrack {
                            source_id: Some(listen.track.id),
                            title: listen.track.title,
                            artist: listen.track.artist,
                            album: listen.track.album,
                            artwork_url: listen.track.artwork_url,
                            duration_secs: listen.track.duration_secs,
                        },
                        played_at: listen.played_at,
                        ms_played: None,
                        play_count: 1,
                    }
                }).collect();
            }
            let saved_track_count = imported.saved_tracks.len();
            let followed_artist_count = imported.followed_artists.len();
            let listening_event_count = imported.listening_history.len();
            let mut imported_track_count = 0usize;
            let mut skipped_playlists = Vec::new();
            let mut truncated_playlist_rows = 0usize;
            // Keep a high global safety ceiling, but always disclose when
            // it prevents a complete import instead of silently truncating.
            let mut track_budget = 100_000usize;
            for playlist in provider_playlists {
                let mut imported_tracks = Vec::new();
                match provider_auth::fetch_provider_playlist_tracks(
                    provider, &tokens.access_token, &playlist.id
                ) {
                    Ok(tracks) => {
                        let keep = tracks.len().min(track_budget);
                        truncated_playlist_rows += tracks.len().saturating_sub(keep);
                        imported_track_count += keep;
                        track_budget -= keep;
                        imported_tracks = tracks.into_iter().take(keep).map(|track| {
                            profile_import::ImportedTrack {
                                source_id: Some(track.id),
                                title: track.title,
                                artist: track.artist,
                                album: track.album,
                                artwork_url: track.artwork_url,
                                duration_secs: track.duration_secs,
                            }
                        }).collect();
                    }
                    Err(error) => skipped_playlists.push(format!("{} ({error})", playlist.name)),
                }
                imported.playlists.push(profile_import::ImportedPlaylist {
                    source_id: Some(playlist.id),
                    name: playlist.name,
                    description: playlist.description,
                    artwork_url: playlist.image_url,
                    tracks: imported_tracks,
                });
            }
            let playlist_count = imported.playlists.len();
            let payload = serde_json::to_string(&imported)
                .map_err(|_| "Could not prepare the imported provider profile".to_string())?;
            let (imported_id, (playlists_added, tracks_added)) = {
                let db_lock = db.lock()
                    .map_err(|_| "The local profile database is unavailable".to_string())?;
                let imported_id = db_lock.save_imported_profile(
                    provider_key,
                    imported.display_name.as_deref(),
                    imported.username.as_deref(),
                    &payload,
                )
                .map_err(|error| format!("Could not save the imported profile: {error}"))?;
                let materialized = match materialize_imported_profile(
                    &db_lock, provider_key, &imported,
                ) {
                    Ok(counts) => counts,
                    Err(error) => {
                        provider_warnings.push(format!("Playlists could not be added: {error}"));
                        (0, 0)
                    }
                };
                (imported_id, materialized)
            };
            if let Some(avatar_url) = imported.avatar_url.as_deref() {
                let _ = cache_profile_avatar(avatar_url, imported_id);
            }
            let ui_for_refresh = ui.clone();
            let db_for_refresh = Arc::clone(&db);
            let _ = slint::invoke_from_event_loop(move || {
                if let Some(ui) = ui_for_refresh.upgrade() {
                    refresh_imported_profile_list(&ui, &db_for_refresh);
                    refresh_playlist_list(&ui, &db_for_refresh);
                }
            });
            let provider_name = match provider {
                provider_auth::OAuthProvider::Spotify => "Spotify",
                provider_auth::OAuthProvider::YoutubeData => "YouTube account",
            };
            let optional_warning_summary = if provider_warnings.is_empty() {
                String::new()
            } else {
                format!(" Optional data: {}.", provider_warnings.join(" · "))
            };
            let playlist_warnings = if skipped_playlists.is_empty() {
                String::new()
            } else {
                format!(" Could not read {} playlist(s): {}.", skipped_playlists.len(), skipped_playlists.join("; "))
            };
            let truncation_warning = if truncated_playlist_rows == 0 {
                String::new()
            } else {
                format!(" IMPORT INCOMPLETE: {truncated_playlist_rows} playlist rows exceeded the 100,000-entry safety ceiling.")
            };
            Ok(format!(
                "Imported {provider_name} profile {} · {playlist_count} playlists · {imported_track_count} playlist entries · {saved_track_count} saved tracks · {followed_artist_count} followed artists · {listening_event_count} listening events · {playlists_added} playable playlists ({tracks_added} tracks).{}{} Playback still uses the provider's own session or the YouTube match; the import itself grants no streaming rights.{}",
                provider_profile.display_name, playlist_warnings, truncation_warning, optional_warning_summary
            ))
        })();
        let status = result.unwrap_or_else(|error| format!("Provider connection failed: {error}"));
        let _ = slint::invoke_from_event_loop(move || {
            if let Some(ui) = ui.upgrade() {
                ui.set_provider_connection_status(status.into());
            }
        });
    });
}

/// The local database keeps provider imports as source IDs so they can be
/// played without copying provider media. Spotify tracks use the normal
/// Spotify-to-YouTube match; both YouTube imports become native yt-dlp
/// streams, but they stay under their own provider row.
fn imported_profile_provider_key(label: &str) -> Option<&'static str> {
    let lower = label.to_ascii_lowercase();
    if lower.contains("spotify") {
        Some("spotify")
    } else if lower.contains("youtube music") || lower.contains("youtube_music") {
        Some("youtube_music")
    } else if lower.contains("youtube") {
        Some("youtube")
    } else {
        None
    }
}

fn imported_track_source_id(provider_key: &str, raw: &str) -> Option<String> {
    let value = raw.trim();
    if value.is_empty() {
        return None;
    }
    match provider_key {
        "spotify" => {
            // Account exports use a bare id, a spotify:track: URI, or a URL.
            let id = value.strip_prefix("spotify:track:").unwrap_or(value);
            let id = id.split("/track/").nth(1).unwrap_or(id);
            let id = id.split(|ch| ch == '?' || ch == '#').next().unwrap_or(id);
            if id.starts_with("spotify-export-unavailable-row-")
                || id.len() > 64
                || !id.bytes().all(|byte| byte.is_ascii_alphanumeric())
            {
                return None;
            }
            Some(id.to_string())
        }
        "youtube" | "youtube_music" => {
            if value.len() > 64
                || !value.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
            {
                return None;
            }
            Some(value.to_string())
        }
        _ => None,
    }
}

fn imported_track_to_unified(
    provider_key: &str,
    track: &profile_import::ImportedTrack,
) -> Option<UnifiedTrack> {
    let source_id = imported_track_source_id(provider_key, track.source_id.as_deref()?)?;
    let title = track.title.trim();
    if title.is_empty() {
        return None;
    }
    let artist = if track.artist.trim().is_empty() {
        "Unknown artist".to_string()
    } else {
        track.artist.trim().to_string()
    };
    let common = ProviderTrackRecord {
        source: if provider_key == "spotify" { AudioSourceKind::Spotify } else { AudioSourceKind::YouTube },
        source_track_id: source_id.clone(),
        title: title.to_string(),
        artists: vec![artist],
        album: track.album.clone().filter(|album| !album.trim().is_empty()),
        artwork_url: track.artwork_url.clone()
            .filter(|url| url.starts_with("https://"))
            .or_else(|| {
                matches!(provider_key, "youtube" | "youtube_music")
                    .then(|| format!("https://i.ytimg.com/vi/{source_id}/hqdefault.jpg"))
            }),
        duration_secs: track.duration_secs,
        isrc: None,
    };
    match provider_key {
        "spotify" => Some(UnifiedTrack::from_provider(
            common,
            PlaybackAccess::ExternalHandoff,
            PlaybackTarget::ExternalHandoff {
                url: format!("https://open.spotify.com/track/{source_id}"),
            },
        )),
        "youtube" | "youtube_music" => Some(UnifiedTrack::from_provider(
            common,
            PlaybackAccess::DirectStream,
            PlaybackTarget::Native(PlaybackSource::RemoteStream {
                provider_id: "youtube".into(),
                provider_track_id: source_id,
            }),
        )),
        _ => None,
    }
}

fn materialize_imported_playlist(
    db: &LibraryDatabase,
    provider_key: &str,
    name: &str,
    marker: &str,
    imported_tracks: &[profile_import::ImportedTrack],
) -> Result<(bool, usize), String> {
    let mut seen = HashSet::new();
    let tracks = imported_tracks
        .iter()
        .filter_map(|track| imported_track_to_unified(provider_key, track))
        .filter(|track| seen.insert(track.id))
        .collect::<Vec<_>>();
    if tracks.is_empty() {
        return Ok((false, 0));
    }
    let playlist_id = db
        .create_playlist(name, Some(marker))
        .map_err(|error| error.to_string())?;
    let mut added = 0usize;
    for track in tracks {
        if db.upsert_unified_track(&track).is_err() {
            continue;
        }
        if db.add_track_to_playlist(playlist_id, track.id).is_ok() {
            added += 1;
        }
    }
    Ok((true, added))
}

/// Turn imported playlists and saved tracks into real local playlists and
/// provider-backed tracks. The marker makes reconnecting an account
/// idempotent instead of duplicating every playlist on each sign-in.
fn materialize_imported_profile(
    db: &LibraryDatabase,
    provider_key: &str,
    profile: &profile_import::ImportedProfile,
) -> Result<(usize, usize), String> {
    let mut markers = db
        .get_playlists()
        .map_err(|error| error.to_string())?
        .into_iter()
        .filter_map(|playlist| playlist.description)
        .collect::<HashSet<_>>();
    let marker_prefix = format!("raptor-import:{provider_key}:");
    let mut created = 0usize;
    let mut added = 0usize;

    for (index, playlist) in profile.playlists.iter().enumerate() {
        let source_key = playlist
            .source_id
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("index-{index}"));
        let marker = format!("{marker_prefix}playlist:{source_key}");
        if markers.contains(&marker) {
            continue;
        }
        let (was_created, track_count) = materialize_imported_playlist(
            db,
            provider_key,
            &playlist.name,
            &marker,
            &playlist.tracks,
        )?;
        if was_created {
            markers.insert(marker);
            created += 1;
            added += track_count;
        }
    }

    if !profile.saved_tracks.is_empty() {
        let marker = format!("{marker_prefix}saved-tracks");
        if !markers.contains(&marker) {
            let name = match provider_key {
                "spotify" => "Saved tracks · Spotify",
                "youtube" => "Saved videos · YouTube",
                _ => "Liked songs · YouTube Music",
            };
            let (was_created, track_count) = materialize_imported_playlist(
                db,
                provider_key,
                name,
                &marker,
                &profile.saved_tracks,
            )?;
            if was_created {
                created += 1;
                added += track_count;
            }
        }
    }

    Ok((created, added))
}

fn imported_track_from_ytmusic(track: ytmusic::YtMusicTrack) -> profile_import::ImportedTrack {
    let artwork_url = Some(format!("https://i.ytimg.com/vi/{}/hqdefault.jpg", track.video_id));
    profile_import::ImportedTrack {
        source_id: Some(track.video_id),
        title: track.title,
        artist: track.artist,
        album: track.album,
        artwork_url,
        duration_secs: track.duration_secs,
    }
}

/// Signs in to YouTube Music in a Raptor Music window, saves its private
/// cookie session for yt-dlp, and imports the account's playlists and liked
/// songs as a separate profile. Nothing here downloads audio.
fn start_youtube_music_connection(
    ui: slint::Weak<MainWindow>,
    db: Arc<Mutex<LibraryDatabase>>,
) {
    std::thread::spawn(move || {
        let result = (|| -> Result<String, String> {
            let session = web_signin::youtube_music_web_login()?;
            let library = ytmusic::fetch_library(&session.cookie_file)?;
            let account_name = library.account_name.clone()
                .or(session.account_name.clone())
                .filter(|name| !name.trim().is_empty())
                .unwrap_or_else(|| "YouTube Music account".into());
            let playlist_count = library.playlists.len();
            let playlist_track_count: usize = library.playlists.iter()
                .map(|playlist| playlist.tracks.len()).sum();
            let liked_count = library.liked_songs.len();
            if playlist_count == 0 && liked_count == 0 {
                return Err(
                    "YouTube Music returned no playlists or liked songs. Sign in again, or add music to your library first."
                        .to_string(),
                );
            }

            let imported = profile_import::ImportedProfile {
                source: "YouTube Music account".into(),
                display_name: Some(account_name.clone()),
                username: Some(account_name.clone()),
                playlists: library.playlists.into_iter().map(|playlist| {
                    profile_import::ImportedPlaylist {
                        source_id: Some(playlist.id),
                        name: playlist.name,
                        description: None,
                        artwork_url: None,
                        tracks: playlist.tracks.into_iter()
                            .map(imported_track_from_ytmusic).collect(),
                    }
                }).collect(),
                saved_tracks: library.liked_songs.into_iter()
                    .map(imported_track_from_ytmusic).collect(),
                ..profile_import::ImportedProfile::default()
            };
            let payload = serde_json::to_string(&imported)
                .map_err(|_| "Could not prepare the imported YouTube Music profile".to_string())?;
            let (playlists_added, tracks_added) = {
                let db_lock = db.lock()
                    .map_err(|_| "The local profile database is unavailable".to_string())?;
                db_lock.save_imported_profile(
                    "youtube_music",
                    Some(&account_name),
                    Some(&account_name),
                    &payload,
                )
                .map_err(|error| format!("Could not save the imported YouTube Music profile: {error}"))?;
                materialize_imported_profile(&db_lock, "youtube_music", &imported)
                    .map_err(|error| format!("Could not add the imported playlists: {error}"))?
            };

            let ui_for_refresh = ui.clone();
            let db_for_refresh = Arc::clone(&db);
            let _ = slint::invoke_from_event_loop(move || {
                if let Some(ui) = ui_for_refresh.upgrade() {
                    refresh_imported_profile_list(&ui, &db_for_refresh);
                    refresh_playlist_list(&ui, &db_for_refresh);
                }
            });
            Ok(format!(
                "Imported YouTube Music profile {account_name} · {playlist_count} playlists · {playlist_track_count} playlist tracks · {liked_count} liked songs · {playlists_added} playable playlists ({tracks_added} tracks). Playback uses the same signed-in session."
            ))
        })();
        let status = result.unwrap_or_else(|error| format!("YouTube Music connection failed: {error}"));
        let _ = slint::invoke_from_event_loop(move || {
            if let Some(ui) = ui.upgrade() {
                ui.set_provider_connection_status(status.into());
            }
        });
    });
}

fn disconnect_youtube_music(ui: slint::Weak<MainWindow>) {
    std::thread::spawn(move || {
        let status = match web_signin::remove_youtube_cookie_file() {
            Ok(()) => "Disconnected YouTube Music and removed its saved session. Imported profile data is unchanged.".to_string(),
            Err(error) => format!("Could not disconnect YouTube Music: {error}"),
        };
        let _ = slint::invoke_from_event_loop(move || {
            if let Some(ui) = ui.upgrade() {
                ui.set_provider_connection_status(status.into());
            }
        });
    });
}

fn disconnect_provider(provider: &'static str, ui: slint::Weak<MainWindow>) {
    std::thread::spawn(move || {
        let status = match token_store::remove_tokens(provider) {
            Ok(()) => format!("Disconnected {} and removed its saved credentials.", provider),
            Err(error) => format!("Could not disconnect {}: {}", provider, error),
        };
        let _ = slint::invoke_from_event_loop(move || {
            if let Some(ui) = ui.upgrade() {
                ui.set_provider_connection_status(status.into());
            }
        });
    });
}

#[derive(Clone, Debug)]
struct AudiusArtist {
    id: String,
    name: String,
    handle: String,
    provider: String,
    external_url: Option<String>,
    artwork_url: Option<String>,
    followers: Option<u64>,
    track_count: Option<u64>,
}

#[derive(Clone, Debug)]
struct AudiusCollection {
    id: String,
    title: String,
    creator: String,
    kind: String,
    provider: String,
    external_url: Option<String>,
    artwork_url: Option<String>,
}

#[derive(Clone, Debug)]
struct AudiusArtistProfile {
    name: String,
    handle: String,
    bio: String,
    follower_count: u64,
    track_count: u64,
    albums: Vec<AudiusCollection>,
    tracks: Vec<UnifiedTrack>,
}

impl From<CatalogArtist> for AudiusArtist {
    fn from(artist: CatalogArtist) -> Self {
        Self {
            id: artist.id,
            name: artist.name,
            handle: artist.handle,
            provider: artist.provider,
            external_url: artist.external_url,
            artwork_url: artist.artwork_url,
            followers: artist.followers,
            track_count: artist.track_count,
        }
    }
}

impl From<CatalogCollection> for AudiusCollection {
    fn from(collection: CatalogCollection) -> Self {
        Self {
            id: collection.id,
            title: collection.title,
            creator: collection.creator,
            kind: collection.kind,
            provider: collection.provider,
            external_url: collection.external_url,
            artwork_url: collection.artwork_url,
        }
    }
}

impl From<ProviderArtistProfile> for AudiusArtistProfile {
    fn from(profile: ProviderArtistProfile) -> Self {
        Self {
            name: profile.name,
            handle: profile.handle,
            bio: profile.bio,
            follower_count: profile.follower_count,
            track_count: profile.track_count,
            albums: profile.albums.into_iter().map(Into::into).collect(),
            tracks: profile.tracks,
        }
    }
}

use slint::Model;
use raptor_audio::cancel::CancelToken;
use raptor_audio::engine::AudioDecoder;
use raptor_audio::player::AudioPlayer;
use raptor_audio::providers::{
    AudiusAdapter, BandcampAdapter, CatalogArtist, CatalogCollection,
    PageCache, ProviderArtistProfile, ProviderSearchPage, SearchProvider, SearchRequest,
    SearchSort, SoundCloudAdapter, SpotifyAdapter, YouTubeAdapter,
};
use raptor_library::{LibraryDatabase, Playlist, QueueEntry};
use raptor_core::models::{Track, PlaybackSource, PlayerState, PlayerEvent, UnifiedTrack, PlaybackTarget, AudioSourceKind, PlaybackAccess, ProviderTrackRecord};
use raptor_core::podcast::{parse_feed, parse_itunes_search, PodcastShow};
use raptor_core::playback::{
    decide_previous, plan_queue_replacement, radio_append_positions, PreviousAction,
};
use raptor_core::queue::{QueueAction, QueueManager};

const TRACK_PROVIDER_KEYS: [&str; 5] = ["spotify", "soundcloud", "youtube", "audius", "bandcamp"];
const TRACK_PROVIDER_LABELS: [&str; 5] = ["Spotify", "SoundCloud", "YouTube", "Audius", "Bandcamp"];
const TRACK_PROVIDER_PAGE_SIZES: [u32; 5] = [20, 20, 20, 100, 20];
/// Total pages requested per provider, including the first page. These caps
/// keep catalog search broad while bounding memory, network use, and the
/// latency of a slow provider. Bandcamp's autocomplete has no continuation.
const TRACK_PROVIDER_MAX_PAGES: [u32; 5] = [4, 4, 2, 3, 1];
const MAX_CATALOG_TRACKS: usize = 500;
const MAX_CATALOG_ARTISTS: usize = 80;
const MAX_CATALOG_COLLECTIONS: usize = 80;
const MAX_CATALOG_PODCASTS: usize = 25;
const CATALOG_PAGE_CACHE_TTL: Duration = Duration::from_secs(180);
const CATALOG_PAGE_CACHE_CAPACITY: usize = 48;

/// One shared catalog runtime: adapters reuse their HTTP clients and provider
/// sessions, and the page cache coalesces duplicate in-flight requests and
/// keeps a bounded number of recent pages. Created once, on first search,
/// off the UI thread.
struct ProviderRuntime {
    spotify: Result<SpotifyAdapter, String>,
    soundcloud: Result<SoundCloudAdapter, String>,
    bandcamp: Result<BandcampAdapter, String>,
    youtube: YouTubeAdapter,
    audius: Result<AudiusAdapter, String>,
    pages: PageCache,
}

impl ProviderRuntime {
    fn adapter(&self, key: &str) -> Result<&dyn SearchProvider, String> {
        match key {
            "spotify" => self.spotify.as_ref().map(|adapter| adapter as &dyn SearchProvider).map_err(Clone::clone),
            "soundcloud" => self.soundcloud.as_ref().map(|adapter| adapter as &dyn SearchProvider).map_err(Clone::clone),
            "bandcamp" => self.bandcamp.as_ref().map(|adapter| adapter as &dyn SearchProvider).map_err(Clone::clone),
            "youtube" => Ok(&self.youtube as &dyn SearchProvider),
            "audius" => self.audius.as_ref().map(|adapter| adapter as &dyn SearchProvider).map_err(Clone::clone),
            other => Err(format!("Unknown music provider: {other}")),
        }
    }

    fn load_page(
        &self,
        provider_index: usize,
        query: &str,
        sort: SearchSort,
        offset: u32,
        cancel: Option<&CancelToken>,
    ) -> Result<ProviderSearchPage, String> {
        let Some(key) = TRACK_PROVIDER_KEYS.get(provider_index) else {
            return Err("Unknown music provider".into());
        };
        let limit = TRACK_PROVIDER_PAGE_SIZES[provider_index];
        let cache_key = format!("{key}|{}|{offset}|{limit}|{}", sort.as_str(), query.trim());
        let cancelled_message = raptor_audio::providers::CANCELLED_SEARCH_MESSAGE;
        for attempt in 0..3 {
            if cancel.is_some_and(CancelToken::is_cancelled) {
                return Err(cancelled_message.to_string());
            }
            let result = self.pages.get_or_load(&cache_key, || {
                let adapter = self.adapter(key)?;
                let request = SearchRequest::new(query, offset, limit)
                    .with_sort(sort)
                    .with_cancel(cancel);
                adapter.search_page(&request).map_err(|error| error.to_string())
            });
            match result {
                Err(error)
                    if error == cancelled_message
                        && !cancel.is_some_and(CancelToken::is_cancelled)
                        && attempt < 2 =>
                {
                    // A new search can join the single-flight request of a
                    // just-cancelled search for the same query. Errors are not
                    // cached, so retry once the old flight has left.
                    std::thread::sleep(Duration::from_millis(25));
                }
                other => return other,
            }
        }
        Err(cancelled_message.to_string())
    }

    fn load_collection(&self, collection: &AudiusCollection) -> Result<Vec<UnifiedTrack>, String> {
        let catalog = CatalogCollection {
            provider: collection.provider.clone(),
            id: collection.id.clone(),
            title: collection.title.clone(),
            creator: collection.creator.clone(),
            kind: collection.kind.clone(),
            artwork_url: collection.artwork_url.clone(),
            external_url: collection.external_url.clone(),
            track_count: None,
        };
        let adapter = self.adapter(&collection.provider)?;
        if !adapter.capabilities().collection_playback {
            return Err(if collection.provider == "spotify" {
                "Spotify albums and playlists are metadata only in Raptor Music; play a Spotify song to match its audio on YouTube".into()
            } else {
                format!(
                    "{} albums and playlists are metadata only in Raptor Music",
                    collection_provider_label(&collection.provider)
                )
            });
        }
        adapter.collection_tracks(&catalog).map_err(|error| error.to_string())
    }

    fn load_artist_profile(&self, artist: &AudiusArtist) -> Result<AudiusArtistProfile, String> {
        let catalog = CatalogArtist {
            provider: artist.provider.clone(),
            id: artist.id.clone(),
            name: artist.name.clone(),
            handle: artist.handle.clone(),
            artwork_url: artist.artwork_url.clone(),
            external_url: artist.external_url.clone(),
            followers: artist.followers,
            track_count: artist.track_count,
        };
        let adapter = match artist.provider.as_str() {
            "audius" => self.audius.as_ref().map(|a| a as &dyn SearchProvider).map_err(Clone::clone)?,
            "soundcloud" => self.soundcloud.as_ref().map(|a| a as &dyn SearchProvider).map_err(Clone::clone)?,
            "spotify" => self.spotify.as_ref().map(|a| a as &dyn SearchProvider).map_err(Clone::clone)?,
            "bandcamp" => self.bandcamp.as_ref().map(|a| a as &dyn SearchProvider).map_err(Clone::clone)?,
            other => return Err(format!("{other} artist profiles are not available inside Raptor Music")),
        };
        adapter.artist_profile(&catalog).map(Into::into).map_err(|error| error.to_string())
    }

    fn related_tracks(&self, seed: &UnifiedTrack, limit: usize) -> Result<Vec<UnifiedTrack>, String> {
        let adapter = self.audius.as_ref().map_err(Clone::clone)?;
        adapter.related_tracks(seed, limit).map_err(|error| error.to_string())
    }
}

fn provider_runtime() -> &'static ProviderRuntime {
    static RUNTIME: OnceLock<ProviderRuntime> = OnceLock::new();
    RUNTIME.get_or_init(|| ProviderRuntime {
        spotify: SpotifyAdapter::new().map_err(|error| error.to_string()),
        soundcloud: SoundCloudAdapter::new().map_err(|error| error.to_string()),
        bandcamp: BandcampAdapter::new().map_err(|error| error.to_string()),
        youtube: YouTubeAdapter::new(),
        audius: AudiusAdapter::new().map_err(|error| error.to_string()),
        pages: PageCache::new(CATALOG_PAGE_CACHE_TTL, CATALOG_PAGE_CACHE_CAPACITY),
    })
}

fn catalog_search_sort(sort_method: &str) -> SearchSort {
    SearchSort::from_label(sort_method)
}

fn load_provider_page(
    provider_index: usize,
    query: &str,
    sort: SearchSort,
    offset: u32,
    cancel: &CancelToken,
) -> Result<ProviderSearchPage, String> {
    if cancel.is_cancelled() {
        return Err(raptor_audio::providers::CANCELLED_SEARCH_MESSAGE.to_string());
    }
    provider_runtime().load_page(provider_index, query, sort, offset, Some(cancel))
}

/// A monotonically increasing token for "the user wants this playback now".
/// Natural EOF terminates the audio session before a radio refill can finish,
/// so a session token cannot distinguish "the song ended" from "the user
/// stopped". This counter can: every explicit play or stop bumps it, while a
/// natural end does not. Asynchronous work captures the value and refuses to
/// start if anything newer has happened.
static PLAYBACK_INTENT: AtomicU64 = AtomicU64::new(0);

fn bump_playback_intent() -> u64 {
    PLAYBACK_INTENT.fetch_add(1, Ordering::AcqRel) + 1
}

fn current_playback_intent() -> u64 {
    PLAYBACK_INTENT.load(Ordering::Acquire)
}
use std::sync::{Arc, Mutex, OnceLock};
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::io::{Read, Write};
#[cfg(unix)]
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};
use uuid::Uuid;
use sha2::{Digest, Sha256};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    // Provider sign-in runs in this same executable, but in a fresh process
    // that owns its main thread. Never initialise Slint or the library here:
    // the child's only job is to show the provider page and print a session.
    let mut args = std::env::args().skip(1);
    if args.next().as_deref() == Some("--provider-signin") {
        let provider = args.next().unwrap_or_default();
        if let Err(error) = web_signin::run_signin_cli(&provider) {
            eprintln!("{error}");
            std::process::exit(1);
        }
        std::process::exit(0);
    }

    let db_path = music_data_dir()?.join("raptor_music.db");
    let db = Arc::new(Mutex::new(LibraryDatabase::new(&db_path)?));
    let player = Arc::new(AudioPlayer::new());

    let ui = MainWindow::new()?;
    // Preflight the external tools YouTube/SoundCloud playback depends on and
    // surface a clear warning up front instead of a generic failure mid-play.
    let dependencies = raptor_audio::providers::ytdlp::check_media_dependencies();
    if !dependencies.ok() {
        eprintln!("Raptor Music: {}", dependencies.summary());
        ui.set_player_state_label(dependencies.summary().into());
    }
    let autoplay_setting = Arc::new(AtomicBool::new(true));
    // Radio results prepared while the last queued song is still playing.
    // The key is the seed track id so a stale result can never be used for a
    // different song.
    let radio_cache: Arc<Mutex<Option<(Uuid, Vec<UnifiedTrack>)>>> = Arc::new(Mutex::new(None));
    restore_provider_connections(ui.as_weak());
    {
        let db_lock = db.lock().unwrap();
        let saved_autoplay = db_lock.get_state_value("player_autoplay").ok().flatten().as_deref() != Some("false");
        autoplay_setting.store(saved_autoplay, Ordering::Release);
        ui.set_autoplay_enabled(saved_autoplay);
        ui.set_discord_presence_enabled(db_lock.get_state_value("discord_presence_enabled").ok().flatten().as_deref() == Some("true"));
        ui.set_discord_client_id(db_lock.get_state_value("discord_client_id").ok().flatten().unwrap_or_default().into());
        ui.set_discord_details_template(db_lock.get_state_value("discord_details_template").ok().flatten().unwrap_or_else(|| "{title}".into()).into());
        ui.set_discord_state_template(db_lock.get_state_value("discord_state_template").ok().flatten().unwrap_or_else(|| "by {artist}".into()).into());
        ui.set_discord_custom_phrase(db_lock.get_state_value("discord_custom_phrase").ok().flatten().unwrap_or_else(|| "Jamming out to".into()).into());
        ui.set_discord_developer_portal(discord_developer_portal().into());
        let saved_volume = db_lock.get_state_value("player_volume").ok().flatten()
            .and_then(|value| value.parse::<f32>().ok())
            .filter(|value| value.is_finite())
            .unwrap_or(1.0)
            .clamp(0.0, 1.5);
        let saved_balance = db_lock.get_state_value("player_balance").ok().flatten()
            .and_then(|value| value.parse::<f32>().ok())
            .filter(|value| value.is_finite())
            .unwrap_or(0.0)
            .clamp(-1.0, 1.0);
        player.set_volume(saved_volume);
        ui.set_volume(saved_volume);
        player.set_balance(saved_balance);
        ui.set_balance(saved_balance);
        for (band, key) in [("bass", "player_tone_bass"), ("mid", "player_tone_mid"), ("treble", "player_tone_treble")] {
            let gain = db_lock.get_state_value(key).ok().flatten()
                .and_then(|value| value.parse::<f32>().ok())
                .filter(|value| value.is_finite())
                .unwrap_or(0.0)
                .clamp(-12.0, 12.0);
            player.set_tone_band(band, gain);
            match band {
                "bass" => ui.set_tone_bass(gain),
                "mid" => ui.set_tone_mid(gain),
                _ => ui.set_tone_treble(gain),
            }
        }
    }
    let discord_connection: Arc<Mutex<Option<DiscordConnection>>> = Arc::new(Mutex::new(None));
    let visible_track_ids = Arc::new(Mutex::new(
        db.lock().unwrap().get_all_tracks().unwrap_or_default()
            .into_iter().filter(is_local_track).map(|track| track.id).collect::<Vec<_>>()
    ));
    let selected_track_id: Arc<Mutex<Option<Uuid>>> = Arc::new(Mutex::new(None));
    refresh_track_list(&ui, &db);
    refresh_recent_search_list(&ui, &db);
    refresh_queue_list(&ui, &db);
    refresh_playlist_list(&ui, &db);
    refresh_imported_profile_list(&ui, &db);
    refresh_home_sections(&ui, &db);

    let manual_stopped = Arc::new(AtomicBool::new(false));
    let active_session_token: Arc<Mutex<Option<Uuid>>> = Arc::new(Mutex::new(None));
    let active_playing_queue_entry_id: Arc<Mutex<Option<Uuid>>> = Arc::new(Mutex::new(None));
    // Queue rows that failed in this run. They are skipped by Next/Previous,
    // natural advance, and failure recovery until a track actually starts.
    let failed_queue_entries: Arc<Mutex<HashSet<Uuid>>> = Arc::new(Mutex::new(HashSet::new()));
    let last_seek_at: Arc<Mutex<Option<Instant>>> = Arc::new(Mutex::new(None));
    let online_tracks: Arc<Mutex<Vec<UnifiedTrack>>> = Arc::new(Mutex::new(Vec::new()));
    let online_artists: Arc<Mutex<Vec<AudiusArtist>>> = Arc::new(Mutex::new(Vec::new()));
    let online_collections: Arc<Mutex<Vec<AudiusCollection>>> = Arc::new(Mutex::new(Vec::new()));
    let online_podcasts: Arc<Mutex<Vec<PodcastShow>>> = Arc::new(Mutex::new(Vec::new()));
    let online_podcast_episodes: Arc<Mutex<Vec<UnifiedTrack>>> = Arc::new(Mutex::new(Vec::new()));
    let online_search_generation = Arc::new(AtomicU64::new(0));
    // Cancelling this token stops obsolete searches between network stages
    // and kills an obsolete yt-dlp search instead of waiting for its timeout.
    let search_cancellation: Arc<Mutex<Option<CancelToken>>> = Arc::new(Mutex::new(None));

    {
        let db_lock = db.lock().unwrap();
        if let Ok(Some(saved_id_str)) = db_lock.get_state_value("current_track_id") {
            if let Ok(uuid) = Uuid::parse_str(&saved_id_str) {
                let tracks = db_lock.get_all_tracks().unwrap_or_default();
                if let Some(t) = tracks.iter().find(|tr| tr.id == uuid) {
                    let title = t.title.clone();
                    let artist = t.artist.clone();
                    drop(db_lock);
                    ui.set_current_track_title(title.into());
                    ui.set_current_track_artist(artist.into());
                }
            }
        }
    }

    let db_path_clone = db_path.clone();
    let ui_handle_scan = ui.as_weak();
    let visible_ids_for_scan = Arc::clone(&visible_track_ids);
    let selected_id_for_scan = Arc::clone(&selected_track_id);

    ui.on_scan_directory_clicked(move || {
        if let Some(folder) = rfd::FileDialog::new().pick_folder() {
            let db_path_inner = db_path_clone.clone();
            let ui_weak = ui_handle_scan.clone();
            let visible_ids = Arc::clone(&visible_ids_for_scan);
            let selected_id = Arc::clone(&selected_id_for_scan);
            std::thread::spawn(move || {
                if let Ok(mut worker_db) = LibraryDatabase::new(db_path_inner) {
                    walk_dir_and_import(&folder, &mut worker_db);
                    let updated_tracks = worker_db.get_all_tracks().unwrap_or_default()
                        .into_iter().filter(is_local_track).collect::<Vec<_>>();
                    *visible_ids.lock().unwrap() = updated_tracks.iter().map(|track| track.id).collect();
                    *selected_id.lock().unwrap() = None;
                    let updated_tracks_for_ui = updated_tracks;

                    let _ = slint::invoke_from_event_loop(move || {
                        if let Some(ui) = ui_weak.upgrade() {
                            ui.set_search_query("".into());
                            ui.set_selected_track_index(-1);
                            let new_slint_tracks = tracks_to_slint(&updated_tracks_for_ui);
                            ui.set_track_list(slint::ModelRc::new(slint::VecModel::from(new_slint_tracks)));
                        }
                    });
                }
            });
        }
    });


    let db_for_discord_settings = Arc::clone(&db);
    let connection_for_discord_settings = Arc::clone(&discord_connection);
    let ui_handle_discord_settings = ui.as_weak();
    ui.on_save_discord_presence_clicked(move || {
        let ui = match ui_handle_discord_settings.upgrade() { Some(ui) => ui, None => return };
        let enabled = ui.get_discord_presence_enabled();
        let client_id = ui.get_discord_client_id().to_string().trim().to_string();
        let details = ui.get_discord_details_template().to_string();
        let state = ui.get_discord_state_template().to_string();
        let custom_phrase = ui.get_discord_custom_phrase().to_string();
        let save_error = {
            let db_lock = db_for_discord_settings.lock().unwrap();
            [
                ("discord_presence_enabled", if enabled { "true" } else { "false" }),
                ("discord_client_id", client_id.as_str()),
                ("discord_details_template", details.as_str()),
                ("discord_state_template", state.as_str()),
                ("discord_custom_phrase", custom_phrase.as_str()),
            ]
            .into_iter()
            .find_map(|(key, value)| {
                db_lock.set_state_value(key, value).err().map(|error| error.to_string())
            })
        };
        if let Some(error) = save_error {
            ui.set_discord_presence_status(format!("Could not save Rich Presence settings: {error}").into());
            return;
        }
        if !enabled {
            clear_discord_presence(&mut connection_for_discord_settings.lock().unwrap());
            ui.set_discord_presence_status("Rich Presence is off.".into());
        } else if client_id.is_empty() {
            ui.set_discord_presence_status("Add your Discord application's Client ID, then save.".into());
        } else {
            let title = ui.get_current_track_title().to_string();
            let artist = ui.get_current_track_artist().to_string();
            let result = send_discord_presence(
                &mut connection_for_discord_settings.lock().unwrap(),
                &client_id, &details, &state, &custom_phrase, &title, &artist, "Playing",
            );
            let preview = format!(
                "{} {} · {}",
                render_presence_template(&custom_phrase, &title, &artist, "Playing"),
                render_presence_template(&details, &title, &artist, "Playing"),
                render_presence_template(&state, &title, &artist, "Playing")
            );
            ui.set_discord_presence_preview(preview.into());
            ui.set_discord_presence_status(match result {
                Ok(()) => "Connected to a compatible Discord client.".into(),
                Err(error) => format!("Rich Presence is waiting: {error}").into(),
            });
        }
    });

    let db_for_discord_reset = Arc::clone(&db);
    let connection_for_discord_reset = Arc::clone(&discord_connection);
    let ui_handle_discord_reset = ui.as_weak();
    ui.on_reset_discord_presence_clicked(move || {
        let ui = match ui_handle_discord_reset.upgrade() { Some(ui) => ui, None => return };
        let details = "{title}";
        let state = "by {artist}";
        let custom_phrase = "Jamming out to";
        if let Ok(db_lock) = db_for_discord_reset.lock() {
            let _ = db_lock.set_state_value("discord_details_template", details);
            let _ = db_lock.set_state_value("discord_state_template", state);
            let _ = db_lock.set_state_value("discord_custom_phrase", custom_phrase);
        }
        clear_discord_presence(&mut connection_for_discord_reset.lock().unwrap());
        let title = ui.get_current_track_title().to_string();
        let artist = ui.get_current_track_artist().to_string();
        ui.set_discord_details_template(details.into());
        ui.set_discord_state_template(state.into());
        ui.set_discord_custom_phrase(custom_phrase.into());
        ui.set_discord_presence_preview(
            format!("{custom_phrase} {title} · by {artist}").into()
        );
        ui.set_discord_presence_status("Rich Presence defaults restored. Turn it on again when you are ready.".into());
    });

    let ui_handle_provider_connect = ui.as_weak();
    ui.on_connect_spotify_clicked({
        let ui_weak = ui_handle_provider_connect.clone();
        let db_for_connect = Arc::clone(&db);
        move || start_provider_connection(provider_auth::OAuthProvider::Spotify, ui_weak.clone(), Arc::clone(&db_for_connect))
    });
    ui.on_connect_youtube_clicked({
        let ui_weak = ui_handle_provider_connect.clone();
        let db_for_connect = Arc::clone(&db);
        move || start_provider_connection(provider_auth::OAuthProvider::YoutubeData, ui_weak.clone(), Arc::clone(&db_for_connect))
    });
    ui.on_connect_youtube_music_clicked({
        let ui_weak = ui_handle_provider_connect.clone();
        let db_for_connect = Arc::clone(&db);
        move || start_youtube_music_connection(ui_weak.clone(), Arc::clone(&db_for_connect))
    });
    ui.on_disconnect_youtube_music_clicked({
        let ui_weak = ui_handle_provider_connect.clone();
        move || disconnect_youtube_music(ui_weak.clone())
    });
    ui.on_disconnect_spotify_clicked({
        let ui_weak = ui_handle_provider_connect.clone();
        move || disconnect_provider("spotify", ui_weak.clone())
    });
    ui.on_disconnect_youtube_clicked({
        let ui_weak = ui_handle_provider_connect.clone();
        move || disconnect_provider("youtube", ui_weak.clone())
    });

    let pending_import: Arc<Mutex<Option<profile_import::ImportedProfile>>> = Arc::new(Mutex::new(None));
    let ui_handle_profile_import = ui.as_weak();
    let pending_for_preview = Arc::clone(&pending_import);
    ui.on_import_profile_clicked(move || {
        let selected_files = rfd::FileDialog::new()
            .add_filter("Profile export files", &["json"])
            .pick_files();
        let files = match selected_files {
            Some(files) if !files.is_empty() => files,
            _ => return,
        };
        let ui_weak = ui_handle_profile_import.clone();
        let pending_for_thread = Arc::clone(&pending_for_preview);
        std::thread::spawn(move || {
            let mut combined = profile_import::ImportedProfile::default();
            let mut imported_files = 0usize;
            let mut errors = Vec::new();
            for path in files {
                match std::fs::read_to_string(&path) {
                    Ok(payload) => match profile_import::parse_profile_export(&payload) {
                        Ok(part) => {
                            combined.merge(part);
                            imported_files += 1;
                        }
                        Err(error) => errors.push(format!("{}: {}", path.file_name().unwrap_or_default().to_string_lossy(), error)),
                    },
                    Err(error) => errors.push(format!("{}: {}", path.file_name().unwrap_or_default().to_string_lossy(), error)),
                }
            }
            let summary = combined.summary();
            if imported_files > 0 {
                *pending_for_thread.lock().unwrap() = Some(combined.clone());
            } else {
                *pending_for_thread.lock().unwrap() = None;
            }
            let status = if imported_files == 0 {
                format!("No supported profile data imported. {}", errors.join(" · "))
            } else {
                let identity = combined.display_name.as_deref()
                    .or(combined.username.as_deref()).unwrap_or("Profile");
                let mut message = format!(
                    "{} · {} file(s) · {} playlist(s) / {} playlist tracks · {} saved tracks · {} followed artists · {} library artists · {} listening events · avatar {}. Preview only; nothing has been added to your library yet.",
                    identity, imported_files, summary.playlists, summary.playlist_tracks,
                    summary.saved_tracks, summary.followed_artists, summary.library_artists, summary.listening_events,
                    if summary.has_profile_image { "available" } else { "not included" }
                );
                if !errors.is_empty() {
                    message.push_str(&format!(" Skipped {} file(s): {}", errors.len(), errors.join(" · ")));
                }
                message
            };
            let _ = slint::invoke_from_event_loop(move || {
                if let Some(ui) = ui_weak.upgrade() {
                    ui.set_profile_import_status(status.into());
                }
            });
        });
    });

    let db_for_profile_browse = Arc::clone(&db);
    let ui_handle_profile_browse = ui.as_weak();
    ui.on_refresh_imported_profiles_clicked(move || {
        if let Some(ui) = ui_handle_profile_browse.upgrade() {
            refresh_imported_profile_list(&ui, &db_for_profile_browse);
        }
    });

    let selected_imported_profile = Arc::new(Mutex::new(None::<Uuid>));
    let db_for_profile_materialize = Arc::clone(&db);
    let ui_handle_profile_materialize = ui.as_weak();
    let selected_for_profile_materialize = Arc::clone(&selected_imported_profile);
    ui.on_add_imported_playlists_clicked(move || {
        let ui = match ui_handle_profile_materialize.upgrade() { Some(ui) => ui, None => return };
        let profile_id = match *selected_for_profile_materialize.lock().unwrap() {
            Some(id) => id,
            None => {
                ui.set_imported_profile_detail("Select an imported profile first.".into());
                return;
            }
        };
        let (provider, payload) = {
            let db_lock = db_for_profile_materialize.lock().unwrap();
            let record = db_lock.get_imported_profiles().unwrap_or_default()
                .into_iter()
                .find(|record| record.id == profile_id);
            let Some(record) = record else {
                ui.set_imported_profile_detail("That imported profile no longer exists.".into());
                return;
            };
            let payload = db_lock.get_imported_profile_payload(profile_id).ok().flatten();
            (record.provider, payload)
        };
        let Some(payload) = payload else {
            ui.set_imported_profile_detail("The saved profile payload is missing.".into());
            return;
        };
        let profile = match serde_json::from_str::<profile_import::ImportedProfile>(&payload) {
            Ok(profile) => profile,
            Err(error) => {
                ui.set_imported_profile_detail(format!("This saved profile could not be read: {error}").into());
                return;
            }
        };
        let provider_key = imported_profile_provider_key(&provider)
            .or_else(|| imported_profile_provider_key(&profile.source));
        let Some(provider_key) = provider_key else {
            ui.set_imported_profile_detail("Only Spotify, YouTube and YouTube Music imports can be added as playable playlists.".into());
            return;
        };
        let result = {
            let db_lock = db_for_profile_materialize.lock().unwrap();
            materialize_imported_profile(&db_lock, provider_key, &profile)
        };
        match result {
            Ok((0, 0)) => {
                ui.set_imported_profile_detail("No new playable tracks were found. They may already be in Your playlists, or the export has no provider track IDs.".into());
            }
            Ok((playlists, tracks)) => {
                ui.set_imported_profile_detail(format!("Added {playlists} playlists with {tracks} playable tracks to Your playlists.").into());
                refresh_playlist_list(&ui, &db_for_profile_materialize);
            }
            Err(error) => ui.set_imported_profile_detail(format!("Could not add imported playlists: {error}").into()),
        }
    });

    let selected_for_profile_select = Arc::clone(&selected_imported_profile);
    let db_for_profile_select = Arc::clone(&db);
    let ui_handle_profile_select = ui.as_weak();
    ui.on_imported_profile_selected(move |index| {
        let ui = match ui_handle_profile_select.upgrade() { Some(ui) => ui, None => return };
        let db_lock = db_for_profile_select.lock().unwrap();
        let profiles = db_lock.get_imported_profiles().unwrap_or_default();
        let record = match profiles.get(index as usize) {
            Some(record) => record,
            None => { ui.set_imported_profile_detail("No imported profile selected.".into()); return; }
        };
        *selected_for_profile_select.lock().unwrap() = Some(record.id);
        let detail = match db_lock.get_imported_profile_payload(record.id) {
            Ok(Some(payload)) => match serde_json::from_str::<profile_import::ImportedProfile>(&payload) {
                Ok(profile) => {
                    let summary = profile.summary();
                    let playlists = profile.playlists.iter().take(12).map(|p| format!("• {} ({} tracks)", p.name, p.tracks.len())).collect::<Vec<_>>().join("\\n");
                    let saved = profile.saved_tracks.iter().take(8).map(|t| format!("• {}, {}", t.title, t.artist)).collect::<Vec<_>>().join("\\n");
                    let artists = profile.followed_artists.iter().take(8).map(|a| a.name.clone()).collect::<Vec<_>>().join(", ");
                    let library_artists = profile.library_artists.iter().take(8).map(|a| a.name.clone()).collect::<Vec<_>>().join(", ");
                    let history = profile.listening_history.iter().take(5).map(|h| format!("• {}, {}", h.track.title, h.track.artist)).collect::<Vec<_>>().join("\\n");
                    format!("{} · {}\\n{} playlists · {} saved tracks · {} followed artists · {} library artists · {} listening events\\n\\nPLAYLISTS\\n{}\\n\\nSAVED TRACKS\\n{}\\n\\nFOLLOWED ARTISTS\\n{}\\n\\nLIBRARY ARTISTS\\n{}\\n\\nRECENT LISTENING HISTORY\\n{}\\n\\nImported {}", record.display_name.as_deref().or(record.username.as_deref()).unwrap_or("Imported profile"), record.provider, summary.playlists, summary.saved_tracks, summary.followed_artists, summary.library_artists, summary.listening_events, if playlists.is_empty() { "No playlists in this export" } else { &playlists }, if saved.is_empty() { "No saved tracks in this export" } else { &saved }, if artists.is_empty() { "No followed artists in this export" } else { &artists }, if library_artists.is_empty() { "No library artists in this export" } else { &library_artists }, if history.is_empty() { "No listening history in this export" } else { &history }, record.imported_at)
                }
                Err(error) => format!("This saved profile could not be read: {error}")
            },
            Ok(None) => "The saved profile payload is missing.".to_string(),
            Err(error) => format!("Could not load profile: {error}"),
        };
        ui.set_imported_profile_detail(detail.into());
    });

    // Require a second click before permanently deleting the selected imported profile.
    let selected_for_profile_delete = Arc::clone(&selected_imported_profile);
    let db_for_profile_delete = Arc::clone(&db);
    let ui_handle_profile_delete = ui.as_weak();
    ui.on_delete_imported_profile_clicked(move || {
        let ui = match ui_handle_profile_delete.upgrade() { Some(ui) => ui, None => return };
        let mut selected = selected_for_profile_delete.lock().unwrap();
        let Some(profile_id) = *selected else {
            ui.set_imported_profile_detail("Select an imported profile before removing it.".into());
            return;
        };
        if !ui.get_imported_profile_detail().contains("Confirm removal") {
            ui.set_imported_profile_detail("Confirm removal: click Remove once more to permanently delete this imported profile.".into());
            return;
        }
        let delete_result = {
            db_for_profile_delete.lock().unwrap().delete_imported_profile(profile_id)
        };
        match delete_result {
            Ok(()) => {
                *selected = None;
                for extension in ["jpg", "png"] {
                    if let Ok(path) = profile_avatar_cache_path(profile_id, extension) {
                        let _ = std::fs::remove_file(path);
                    }
                }
                ui.set_imported_profile_detail("Imported profile removed. Your local music library was not changed.".into());
                refresh_imported_profile_list(&ui, &db_for_profile_delete);
            }
            Err(error) => ui.set_imported_profile_detail(format!("Could not remove imported profile: {error}").into()),
        }
    });

    // Persist only after the user explicitly confirms the preview.
    let pending_for_confirm = Arc::clone(&pending_import);
    let db_for_profile_confirm = Arc::clone(&db);
    let ui_handle_profile_confirm = ui.as_weak();
    ui.on_confirm_profile_import_clicked(move || {
        let profile = match pending_for_confirm.lock().unwrap().take() {
            Some(profile) => profile,
            None => {
                if let Some(ui) = ui_handle_profile_confirm.upgrade() {
                    ui.set_profile_import_status("Choose and preview an export before confirming the import.".into());
                }
                return;
            }
        };
        let provider = if profile.source.trim().is_empty() { "Imported profile" } else { profile.source.as_str() };
        let display_name = profile.display_name.as_deref();
        let username = profile.username.as_deref();
        let payload = match serde_json::to_string(&profile) {
            Ok(payload) => payload,
            Err(error) => {
                if let Some(ui) = ui_handle_profile_confirm.upgrade() {
                    ui.set_profile_import_status(format!("Could not prepare profile data: {error}").into());
                }
                return;
            }
        };
        let result = db_for_profile_confirm.lock().unwrap()
            .save_imported_profile(provider, display_name, username, &payload);
        match result {
            Ok(id) => {
                let mut materialize_warning = String::new();
                let (playlists_added, tracks_added) = match imported_profile_provider_key(&profile.source) {
                    Some(provider_key) => {
                        let db_lock = db_for_profile_confirm.lock().unwrap();
                        match materialize_imported_profile(&db_lock, provider_key, &profile) {
                            Ok(counts) => counts,
                            Err(error) => {
                                materialize_warning = format!(" Playlists were not added: {error}.");
                                (0, 0)
                            }
                        }
                    }
                    None => (0, 0),
                };
                if let Some(ui) = ui_handle_profile_confirm.upgrade() {
                    refresh_playlist_list(&ui, &db_for_profile_confirm);
                    ui.set_profile_import_status(format!(
                        "Profile imported · {playlists_added} playable playlists ({tracks_added} tracks) added to Your playlists.{materialize_warning}"
                    ).into());
                }
                let avatar_url = profile.avatar_url.clone();
                let ui_weak = ui_handle_profile_confirm.clone();
                let db_for_avatar = Arc::clone(&db_for_profile_confirm);
                std::thread::spawn(move || {
                    if let Some(url) = avatar_url.as_deref() {
                        let _ = cache_profile_avatar(url, id);
                    }
                    let _ = slint::invoke_from_event_loop(move || {
                        if let Some(ui) = ui_weak.upgrade() {
                            refresh_imported_profile_list(&ui, &db_for_avatar);
                        }
                    });
                });
            }
            Err(error) => {
                if let Some(ui) = ui_handle_profile_confirm.upgrade() {
                    ui.set_profile_import_status(format!("Profile import failed: {error}").into());
                }
            }
        }
    });

    let db_for_search = Arc::clone(&db);
    let visible_ids_for_search = Arc::clone(&visible_track_ids);
    let selected_id_for_search = Arc::clone(&selected_track_id);
    let online_tracks_for_search = Arc::clone(&online_tracks);
    let online_artists_for_search = Arc::clone(&online_artists);
    let online_collections_for_search = Arc::clone(&online_collections);
    let online_podcasts_for_search = Arc::clone(&online_podcasts);
    let online_podcast_episodes_for_search = Arc::clone(&online_podcast_episodes);
    let online_generation_for_search = Arc::clone(&online_search_generation);
    let cancellation_for_search = Arc::clone(&search_cancellation);
    let ui_handle_search = ui.as_weak();
    ui.on_search_changed(move |query| {
        let ui = match ui_handle_search.upgrade() {
            Some(ui) => ui,
            None => return,
        };
        let query = query.to_string();
        let request_generation = online_generation_for_search.fetch_add(1, Ordering::AcqRel) + 1;
        let cancel_token = CancelToken::new();
        if let Some(previous) = cancellation_for_search.lock().unwrap().replace(cancel_token.clone()) {
            previous.cancel();
        }



        let all_tracks = db_for_search.lock().unwrap().get_all_tracks().unwrap_or_default()
            .into_iter().filter(is_local_track).collect::<Vec<_>>();
        // Punctuation should not make a search narrower: "R&B" and "r b"
        // should find the same local rows. If every token is required and the
        // result is empty, fall back to any-token matching so a two-word query
        // still finds a title that only carries one of the words.
        let tokens = search_text::tokens(&query);
        let matching = |require_all: bool| {
            all_tracks.iter().filter(|track| {
                let haystack = format!(
                    "{} {} {}",
                    track.title,
                    track.artist,
                    track.album.as_deref().unwrap_or("")
                ).to_lowercase();
                search_text::matches(&haystack, &tokens, require_all)
            }).cloned().collect::<Vec<_>>()
        };
        let mut filtered = matching(true);
        if filtered.is_empty() && tokens.len() > 1 {
            filtered = matching(false);
        }
        // Last resort: tolerate a small typo in a local title, artist or album.
        // Providers rank their own results, so this only applies to the local
        // library and never replaces a working exact match.
        if filtered.is_empty() {
            filtered = all_tracks.iter().filter(|track| {
                let haystack = format!(
                    "{} {} {}",
                    track.title,
                    track.artist,
                    track.album.as_deref().unwrap_or("")
                ).to_lowercase();
                search_text::fuzzy_matches(&haystack, &tokens)
            }).cloned().collect();
        }

        *visible_ids_for_search.lock().unwrap() = filtered.iter().map(|track| track.id).collect();
        *selected_id_for_search.lock().unwrap() = None;
        ui.set_selected_track_index(-1);
        ui.set_selected_online_track_index(-1);
        ui.set_track_list(slint::ModelRc::new(slint::VecModel::from(tracks_to_slint(&filtered))));

        // The Local Library is intentionally offline-only. Avoid catalog
        // requests while the user is browsing or filtering local files, but
        // the dedicated Search view must query the online providers.
        if ui.get_active_view() != "home" && ui.get_active_view() != "search" {
            *online_tracks_for_search.lock().unwrap() = Vec::new();
            *online_artists_for_search.lock().unwrap() = Vec::new();
            ui.set_online_artist_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
            ui.set_online_collection_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
            ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
            ui.set_podcast_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
            *online_podcasts_for_search.lock().unwrap() = Vec::new();
            ui.set_podcast_episode_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
            *online_podcast_episodes_for_search.lock().unwrap() = Vec::new();
            ui.set_podcast_show_title("".into());
            ui.set_online_search_status("Search is available from the Home or Search view".into());
            return;
        }

        if query.trim().is_empty() {
            *online_tracks_for_search.lock().unwrap() = Vec::new();
            *online_artists_for_search.lock().unwrap() = Vec::new();
            ui.set_online_artist_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
            ui.set_online_collection_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
            ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
            ui.set_podcast_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
            *online_podcasts_for_search.lock().unwrap() = Vec::new();
            ui.set_podcast_episode_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
            *online_podcast_episodes_for_search.lock().unwrap() = Vec::new();
            ui.set_podcast_show_title("".into());
            ui.set_online_search_status("Search artist names, song titles or keywords".into());
            return;
        }

        ui.set_online_search_status("Searching".into());
        ui.set_podcast_episode_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
        *online_podcast_episodes_for_search.lock().unwrap() = Vec::new();
        ui.set_podcast_show_title("".into());
        let (query_scope, query_for_thread) = split_scoped_query(&query);
        let sort_method = ui.get_online_sort_method().to_string();
        let ui_weak = ui_handle_search.clone();
        let db_for_search_history = Arc::clone(&db_for_search);
        let history_query = query.trim().to_string();
        let online_tracks = Arc::clone(&online_tracks_for_search);
        let online_artists = Arc::clone(&online_artists_for_search);
        let online_collections = Arc::clone(&online_collections_for_search);
        let online_podcasts = Arc::clone(&online_podcasts_for_search);
        let generation = Arc::clone(&online_generation_for_search);
        std::thread::spawn(move || {
            // Debounce typing and discard stale responses so a slower network
            // response can never overwrite results for a newer search.
            std::thread::sleep(Duration::from_millis(450));
            if generation.load(Ordering::Acquire) != request_generation || cancel_token.is_cancelled() {
                return;
            }
            // Every provider's first page now carries its own artist and
            // collection entities, so there are no separate Audius entity
            // workers duplicating those requests. Podcasts still run beside
            // the track search because they come from another service.
            let podcast_query = query_for_thread.clone();
            let podcast_worker = std::thread::spawn(move || search_podcast_shows(&podcast_query));
            // Publish a growing track list as each provider answers. One slow
            // or failing provider must not hold the other catalogues back.
            let mut progressive_tracks: Vec<UnifiedTrack> = Vec::new();
            let mut on_provider_result = |provider_index: usize, result: &Result<ProviderSearchPage, String>| {
                let Ok(page) = result else { return; };
                if page.tracks.is_empty()
                    || generation.load(Ordering::Acquire) != request_generation
                    || cancel_token.is_cancelled()
                {
                    return;
                }
                let refined = refine_online_results(page.tracks.clone(), &query_for_thread, query_scope);
                let mut accumulator = TrackAccumulator::new(std::mem::take(&mut progressive_tracks));
                accumulator.extend(refined);
                progressive_tracks = accumulator.tracks;
                let early_tracks = progressive_tracks.clone();
                let early_count = early_tracks.len();
                let provider_label = TRACK_PROVIDER_LABELS[provider_index];
                let ui_early = ui_weak.clone();
                let generation_early = Arc::clone(&generation);
                let online_tracks_early = Arc::clone(&online_tracks);
                let _ = slint::invoke_from_event_loop(move || {
                    if let Some(ui) = ui_early.upgrade() {
                        if generation_early.load(Ordering::Acquire) == request_generation {
                            *online_tracks_early.lock().unwrap() = early_tracks.clone();
                            let early_rows = unified_tracks_to_slint(&early_tracks);
                            ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(early_rows)));
                            ui.set_online_search_status(format!(
                                "{early_count} songs · {provider_label} answered · loading more providers…"
                            ).into());
                        }
                    }
                });
            };
            let track_results = run_track_provider_searches_cancellable(
                &query_for_thread,
                &sort_method,
                &cancel_token,
                &mut on_provider_result,
            );
            if generation.load(Ordering::Acquire) != request_generation || cancel_token.is_cancelled() {
                return;
            }
            let TrackProviderResults { spotify: spotify_result, soundcloud: soundcloud_result, youtube: youtube_result, audius: audius_result, bandcamp: bandcamp_result } = track_results;
            let (audius_page, audius_error) = split_page_result(audius_result);
            let audius_count = audius_page.tracks.len();
            let (spotify_page, spotify_error) = split_page_result(spotify_result);
            let spotify_count = spotify_page.tracks.len();
            let (youtube_page, youtube_error) = split_page_result(youtube_result);
            let youtube_count = youtube_page.tracks.len();
            let (soundcloud_page, soundcloud_error) = split_page_result(soundcloud_result);
            let soundcloud_count = soundcloud_page.tracks.len();
            let (bandcamp_page, bandcamp_error) = split_page_result(bandcamp_result);
            let bandcamp_count = bandcamp_page.tracks.len();
            let initial_next_offsets = [
                spotify_page.next_offset,
                soundcloud_page.next_offset,
                youtube_page.next_offset,
                audius_page.next_offset,
                bandcamp_page.next_offset,
            ];
            let mut page_artists = Vec::new();
            let mut page_collections = Vec::new();
            for page in [&spotify_page, &soundcloud_page, &youtube_page, &audius_page, &bandcamp_page] {
                let (artists, collections) = page_entities(page);
                page_artists.extend(artists);
                page_collections.extend(collections);
            }
            let audius_unified = audius_page.tracks;
            let spotify_tracks = spotify_page.tracks;
            let youtube_tracks = youtube_page.tracks;
            let soundcloud_tracks = soundcloud_page.tracks;
            let bandcamp_tracks = bandcamp_page.tracks;
            // Merge round-robin across providers so no single catalogue can
            // bury the rest: a mainstream hit, a SoundCloud upload, a
            // Bandcamp release and an Audius track sit side by side instead
            // of one provider's first fifty rows filling the whole list.
            let mut tracks = refine_online_results(
                merge_provider_tracks(vec![
                    spotify_tracks,
                    soundcloud_tracks,
                    youtube_tracks,
                    audius_unified,
                    bandcamp_tracks,
                ]),
                &query_for_thread,
                query_scope,
            );
            // Providers see the raw query. If that returned nothing and at
            // least one provider answered, retry once with punctuation
            // reduced to spaces; the result still goes through the same scope
            // filter and ranking.
            let provider_errors = [&audius_error, &spotify_error, &youtube_error, &soundcloud_error, &bandcamp_error];
            let mut broadened = false;
            if provider_fallback_allowed(tracks.is_empty(), &provider_errors) {
                if let Some(fallback_query) = fallback_search_query(&query_for_thread) {
                    let fallback = fallback_provider_tracks(&fallback_query, &sort_method, &cancel_token);
                    if !fallback.is_empty() {
                        tracks = refine_online_results(fallback, &fallback_query, query_scope);
                        broadened = !tracks.is_empty();
                    }
                }
            }
            let count = tracks.len();
            // Publish the song results as soon as the track providers answer.
            // Artists, collections and podcasts are usually a little slower;
            // making the user stare at an empty Search page while those finish
            // was the biggest cause of "search does nothing". The final
            // publish below replaces this provisional status.
            {
                let ui_early = ui_weak.clone();
                let generation_early = Arc::clone(&generation);
                let online_tracks_early = Arc::clone(&online_tracks);
                let early_tracks = tracks.clone();
                let _ = slint::invoke_from_event_loop(move || {
                    if let Some(ui) = ui_early.upgrade() {
                        if generation_early.load(Ordering::Acquire) == request_generation {
                            // The rows are visible before artists, albums and
                            // podcasts finish. Publish the matching data model
                            // in the same step: otherwise a tap lands in
                            // `on_online_track_selected` while `online_tracks`
                            // is still empty, so the row looks clickable but
                            // silently does nothing until the final publish.
                            *online_tracks_early.lock().unwrap() = early_tracks.clone();
                            // TrackData is not Send, so the rows are built here
                            // on the event-loop thread from the Send track list.
                            let early_rows = unified_tracks_to_slint(&early_tracks);
                            ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(early_rows)));
                            ui.set_online_search_status(format!(
                                "{count} songs · finding artists, albums and podcasts"
                            ).into());
                        }
                    }
                });
            }
            // Cached covers render immediately. Fill in the rest in the
            // background and refresh the list without delaying search.
            {
                let tracks_for_prefetch = tracks.clone();
                let tracks_for_ui = tracks.clone();
                let ui_for_art = ui_weak.clone();
                let generation_for_art = Arc::clone(&generation);
                let generation_value = request_generation;
                std::thread::spawn(move || {
                    // Cached covers render immediately. Fill in the rest in the
                    // background and refresh the list without delaying search.
                    // slint::Image is not Send, so TrackData is built on the
                    // event loop thread after the artwork has been cached.
                    prefetch_track_artwork(&tracks_for_prefetch);
                    if generation_for_art.load(Ordering::Acquire) != generation_value {
                        return;
                    }
                    let generation_inner = Arc::clone(&generation_for_art);
                    let _ = slint::invoke_from_event_loop(move || {
                        if let Some(ui) = ui_for_art.upgrade() {
                            if generation_inner.load(Ordering::Acquire) == generation_value {
                                let rows = unified_tracks_to_slint(&tracks_for_ui);
                                ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(rows)));
                            }
                        }
                    });
                });
            }
            let mut podcasts = podcast_worker.join().ok().and_then(|result| result.ok()).unwrap_or_default();
            podcasts.truncate(MAX_CATALOG_PODCASTS);
            let podcast_count = podcasts.len();
            if generation.load(Ordering::Acquire) != request_generation || cancel_token.is_cancelled() {
                return;
            }
            let mut artists = Vec::new();
            merge_online_artists(&mut artists, page_artists);
            let mut collections = Vec::new();
            merge_online_collections(&mut collections, page_collections);
            let artist_error = false;
            let base_collection_count = collections.len();
            let base_artist_count = artists.len();
            add_derived_albums(&mut collections, &tracks);
            add_derived_artists(&mut artists, &tracks);
            collections.truncate(MAX_CATALOG_COLLECTIONS);
            artists.truncate(MAX_CATALOG_ARTISTS);
            let collection_count = collections.len();
            let artist_count = artists.len();
            let derived_album_count = collection_count.saturating_sub(base_collection_count);
            let derived_artist_count = artist_count.saturating_sub(base_artist_count);
            // Album and artist rows carry their own provider artwork. Cache it
            // before the final list is published, so those views no longer
            // show blank covers while tracks already have theirs.
            let mut extra_artwork = collections.iter()
                .filter_map(|item| item.artwork_url.clone())
                .collect::<Vec<_>>();
            extra_artwork.extend(artists.iter().filter_map(|artist| artist.artwork_url.clone()));
            extra_artwork.extend(podcasts.iter().filter_map(|show| show.artwork_url.clone()));
            // Covers are a nicety, not a reason to hold the result list hostage:
            // spend a short budget on the first rows, then let the rest land in
            // the cache from a detached worker for the next render.
            let remaining = prefetch_artwork_urls_until(
                extra_artwork,
                Some(Instant::now() + Duration::from_millis(1200)),
            );
            if !remaining.is_empty() {
                // The first render can only draw covers that are already in
                // the cache. When the rest finish, republish every result
                // category so album and artist rows stop showing letter
                // tiles even though the search itself already returned.
                let ui_after_art = ui_weak.clone();
                let generation_after_art = Arc::clone(&generation);
                let collections_after_art = collections.clone();
                let artists_after_art = artists.clone();
                let podcasts_after_art = podcasts.clone();
                std::thread::spawn(move || {
                    prefetch_artwork_urls(remaining);
                    let _ = slint::invoke_from_event_loop(move || {
                        if let Some(ui) = ui_after_art.upgrade() {
                            if generation_after_art.load(Ordering::Acquire) == request_generation {
                                ui.set_online_artist_list(slint::ModelRc::new(slint::VecModel::from(
                                    artist_track_rows(&artists_after_art))));
                                ui.set_online_collection_list(slint::ModelRc::new(slint::VecModel::from(
                                    collection_track_rows(&collections_after_art))));
                                ui.set_podcast_list(slint::ModelRc::new(slint::VecModel::from(
                                    podcast_track_rows(&podcasts_after_art))));
                            }
                        }
                    });
                });
            }
            // All provider workers have now completed. Recheck before publishing any
            // shared models so a newly typed query cannot inherit stale search state.
            if generation.load(Ordering::Acquire) != request_generation {
                return;
            }
            *online_tracks.lock().unwrap() = tracks.clone();
            *online_collections.lock().unwrap() = collections.clone();
            *online_artists.lock().unwrap() = artists.clone();
            *online_podcasts.lock().unwrap() = podcasts.clone();
            let mut status = format!("{count} tracks · {artist_count} artists · {collection_count} albums and playlists · {podcast_count} podcasts");
            if broadened {
                status.push_str(" · broader punctuation match");
            }
            if derived_album_count > 0 || derived_artist_count > 0 {
                status.push_str(&format!(
                    " · {derived_album_count} albums and {derived_artist_count} artists from these results"
                ));
            }
            if spotify_count > 0 {
                status.push_str(&format!(" · {spotify_count} Spotify tracks"));
            } else if let Some(error) = &spotify_error {
                status.push_str(&format!(" · Spotify search failed: {}", short_error(error)));
            }
            if youtube_count > 0 {
                status.push_str(&format!(" · {youtube_count} YouTube videos"));
            } else if let Some(error) = &youtube_error {
                status.push_str(&format!(" · YouTube search failed: {}", short_error(error)));
            }
            if soundcloud_count > 0 {
                status.push_str(&format!(" · {soundcloud_count} SoundCloud tracks"));
            } else if let Some(error) = &soundcloud_error {
                status.push_str(&format!(" · SoundCloud search failed: {}", short_error(error)));
            }
            if bandcamp_count > 0 {
                status.push_str(&format!(" · {bandcamp_count} Bandcamp tracks"));
            } else if let Some(error) = &bandcamp_error {
                status.push_str(&format!(" · Bandcamp search failed: {}", short_error(error)));
            }
            if audius_count > 0 {
                status.push_str(&format!(" · {audius_count} Audius tracks"));
            } else if let Some(error) = &audius_error {
                status.push_str(&format!(" · Audius search failed: {}", short_error(error)));
            }
            if count == 0 && artist_count == 0 && collection_count == 0 && podcast_count == 0 {
                // Never leave a bare "no results": name the providers that
                // failed and the ones that simply are not configured, so a
                // broken source does not look like an empty catalogue.
                let mut problems = Vec::new();
                for (label, error) in [
                    ("Spotify", &spotify_error),
                    ("YouTube", &youtube_error),
                    ("SoundCloud", &soundcloud_error),
                    ("Bandcamp", &bandcamp_error),
                    ("Audius", &audius_error),
                ] {
                    if let Some(error) = error {
                        problems.push(format!("{label} search failed ({})", short_error(error)));
                    }
                }


                if problems.is_empty() {
                    status = "No matching tracks, artists, albums, playlists or podcasts found".to_string();
                } else {
                    status = format!("No matching tracks found · {}", problems.join(" · "));
                }
            }
            if artist_error {
                status.push_str(" · Some artist results are unavailable");
            }
            // Only the settled query is remembered: stale generations return
            // before reaching this point, so typing "ra", "raz", "razt"
            // leaves one useful suggestion, not three prefixes.
            let search_history = {
                let db_lock = db_for_search_history.lock().unwrap();
                remember_recent_search(&db_lock, &history_query);
                recent_searches(&db_lock)
            };
            // Keep a snapshot for the incremental loader before the final
            // publish closure takes ownership of the initial lists. The
            // loader runs on this background worker and appends later pages
            // while the UI stays responsive.
            let ui_for_continuation = ui_weak.clone();
            let generation_for_continuation = Arc::clone(&generation);
            let continuation_tracks_seed = tracks.clone();
            let continuation_artists_seed = artists.clone();
            let continuation_collections_seed = collections.clone();
            let continuation_next_offsets = initial_next_offsets;
            let _ = slint::invoke_from_event_loop(move || {
                if let Some(ui) = ui_weak.upgrade() {
                    if generation.load(Ordering::Acquire) == request_generation {
                        // TrackData contains slint::Image which is not Send, so
                        // it must be built on the event loop thread.
                        let rows = unified_tracks_to_slint(&tracks);
                        let collection_rows = collection_track_rows(&collections);
                        let podcast_rows = podcast_track_rows(&podcasts);
                        let artist_rows = artist_track_rows(&artists);
                        ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(rows)));
                        ui.set_online_artist_list(slint::ModelRc::new(slint::VecModel::from(artist_rows)));
                        ui.set_online_collection_list(slint::ModelRc::new(slint::VecModel::from(collection_rows)));
                        ui.set_podcast_list(slint::ModelRc::new(slint::VecModel::from(podcast_rows)));
                        ui.set_online_search_status(status.into());
                        ui.set_recent_search_list(slint::ModelRc::new(slint::VecModel::from(
                            search_history.into_iter()
                                .map(Into::into)
                                .collect::<Vec<slint::SharedString>>())));
                    }
                }
            });
            // Load later provider pages automatically after the first page is
            // already on screen. Each round fetches at most one page per
            // provider, skips fields for stale searches, and stops at the
            // documented per-provider page and total catalog bounds.
            run_catalog_continuation(CatalogContinuation {
                ui: ui_for_continuation,
                generation: generation_for_continuation,
                request_generation,
                cancel: cancel_token,
                query: query_for_thread,
                sort: catalog_search_sort(&sort_method),
                scope: query_scope,
                tracks: continuation_tracks_seed,
                artists: continuation_artists_seed,
                collections: continuation_collections_seed,
                shared_tracks: online_tracks,
                shared_artists: online_artists,
                shared_collections: online_collections,
                counts: [spotify_count, soundcloud_count, youtube_count, audius_count, bandcamp_count],
                errors: [spotify_error, soundcloud_error, youtube_error, audius_error, bandcamp_error],
                next_offsets: continuation_next_offsets,
                extra_pages: [1, 1, 1, 1, 1],
                podcast_count,
                broadened,
                artist_results_error: artist_error,
            });
        });
    });

    let visible_ids_for_select = Arc::clone(&visible_track_ids);
    let selected_id_for_select = Arc::clone(&selected_track_id);
    let ui_handle_select = ui.as_weak();
    ui.on_track_selected(move |idx| {
        let id = visible_ids_for_select.lock().unwrap().get(idx as usize).copied();
        if let Some(id) = id {
            *selected_id_for_select.lock().unwrap() = Some(id);
            if let Some(ui) = ui_handle_select.upgrade() {
                ui.set_selected_track_index(idx);
                ui.set_selected_online_track_index(-1);
            }
        }
    });

    let online_tracks_for_select = Arc::clone(&online_tracks);
    let db_for_online_select = Arc::clone(&db);
    let selected_id_for_online_select = Arc::clone(&selected_track_id);
    let ui_handle_online_select = ui.as_weak();
    ui.on_online_track_selected(move |idx| {
        let track = online_tracks_for_select.lock().unwrap().get(idx as usize).cloned();
        if let Some(track) = track {
            // Keep the selection even if the library write fails: a search
            // result must remain playable while the database catches up.
            let saved = db_for_online_select.lock().unwrap().upsert_unified_track(&track).is_ok();
            *selected_id_for_online_select.lock().unwrap() = Some(track.id);
            if let Some(ui) = ui_handle_online_select.upgrade() {
                ui.set_selected_online_track_index(idx);
                ui.set_selected_track_index(-1);
                ui.set_player_state_label(if saved {
                    "Online track selected · Add selected to queue".into()
                } else {
                    "Online track selected · it could not be saved to your library".into()
                });
            }
        }
    });

    let podcasts_for_select = Arc::clone(&online_podcasts);
    let episodes_for_podcast = Arc::clone(&online_podcast_episodes);
    let generation_for_podcast = Arc::clone(&online_search_generation);
    let ui_handle_podcast = ui.as_weak();
    ui.on_podcast_selected(move |idx| {
        let show = podcasts_for_select.lock().unwrap().get(idx as usize).cloned();
        let Some(show) = show else { return; };
        let request_generation = generation_for_podcast.fetch_add(1, Ordering::AcqRel) + 1;
        let Some(ui) = ui_handle_podcast.upgrade() else { return; };
        ui.set_online_search_status(format!("Loading {}", show.title).into());
        ui.set_player_state_label("Loading episodes".into());
        ui.set_podcast_show_title(show.title.clone().into());
        ui.set_podcast_episode_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
        let ui_weak = ui_handle_podcast.clone();
        let tracks_state = Arc::clone(&episodes_for_podcast);
        let generation_state = Arc::clone(&generation_for_podcast);
        let show_title = show.title.clone();
        std::thread::spawn(move || {
            let result = fetch_podcast_episodes(&show);
            match result {
                Ok(tracks) => {
                    prefetch_track_artwork(&tracks);
                    let count = tracks.len();
                    let title = show_title.clone();
                    let _ = slint::invoke_from_event_loop(move || {
                        if let Some(ui) = ui_weak.upgrade() {
                            if generation_state.load(Ordering::Acquire) == request_generation {
                                *tracks_state.lock().unwrap() = tracks;
                                let rows = unified_tracks_to_slint(&tracks_state.lock().unwrap());
                                ui.set_podcast_episode_list(slint::ModelRc::new(
                                    slint::VecModel::from(rows)
                                ));
                                ui.set_selected_online_track_index(-1);
                                ui.set_online_search_status(
                                    format!("{title} · {count} episodes").into(),
                                );
                                ui.set_player_state_label(
                                    "Tap an episode to play the show in order".into(),
                                );
                            }
                        }
                    });
                }
                Err(error) => {
                    let title = show_title.clone();
                    let _ = slint::invoke_from_event_loop(move || {
                        if let Some(ui) = ui_weak.upgrade() {
                            if generation_state.load(Ordering::Acquire) == request_generation {
                                ui.set_online_search_status(format!("{title} · {error}").into());
                                ui.set_podcast_episode_list(slint::ModelRc::new(
                                    slint::VecModel::from(Vec::<TrackData>::new())
                                ));
                                ui.set_player_state_label(
                                    "That podcast's episodes could not be loaded".into(),
                                );
                            }
                        }
                    });
                }
            }
        });
    });

    let episodes_for_episode_select = Arc::clone(&online_podcast_episodes);
    let db_for_episode_select = Arc::clone(&db);
    let player_for_episode_select = Arc::clone(&player);
    let session_for_episode_select = Arc::clone(&active_session_token);
    let entry_for_episode_select = Arc::clone(&active_playing_queue_entry_id);
    let ui_handle_episode_select = ui.as_weak();
    ui.on_podcast_episode_selected(move |idx| {
        let episodes = episodes_for_episode_select.lock().unwrap().clone();
        let Some(_) = episodes.get(idx as usize) else { return; };
        let Some(ui) = ui_handle_episode_select.upgrade() else { return; };
        ui.set_player_state_label("Loading episode".into());
        play_queue_from_tracks_at(
            &ui,
            &player_for_episode_select,
            &db_for_episode_select,
            episodes,
            idx as usize,
            &session_for_episode_select,
            &entry_for_episode_select,
        );
    });

    let collections_for_select = Arc::clone(&online_collections);
    let tracks_for_collection = Arc::clone(&online_tracks);
    let generation_for_collection = Arc::clone(&online_search_generation);
    let ui_handle_collection = ui.as_weak();
    ui.on_collection_selected(move |idx| {
        let collection = collections_for_select.lock().unwrap().get(idx as usize).cloned();
        let Some(collection) = collection else { return; };
        if collection.provider == "search" {
            // This path is local-only: invalidate any in-flight provider
            // search before replacing the list so a late response cannot
            // overwrite the album the user just opened.
            generation_for_collection.fetch_add(1, Ordering::AcqRel);
            let album = collection.title.trim().to_lowercase();
            let creator = collection.creator.trim().to_lowercase();
            let filtered = tracks_for_collection.lock().unwrap().iter()
                .filter(|track| {
                    track.album.as_deref()
                        .map(|value| value.trim().to_lowercase() == album)
                        .unwrap_or(false)
                        && (creator.is_empty() || track.artists.iter().any(|artist| {
                            artist.trim().to_lowercase() == creator
                        }))
                })
                .cloned()
                .collect::<Vec<_>>();
            let count = filtered.len();
            *tracks_for_collection.lock().unwrap() = filtered;
            if let Some(ui) = ui_handle_collection.upgrade() {
                let rows = unified_tracks_to_slint(&tracks_for_collection.lock().unwrap());
                ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(rows)));
                ui.set_selected_online_track_index(-1);
                ui.set_online_search_status(if count == 0 {
                    format!("{} · no other tracks from this album in the current results", collection.title).into()
                } else {
                    format!("{} · {} tracks from these search results", collection.title, count).into()
                });
            }
            return;
        }
        let request_generation = generation_for_collection.fetch_add(1, Ordering::AcqRel) + 1;
        if let Some(ui) = ui_handle_collection.upgrade() {
            ui.set_online_search_status(format!("Loading {}", collection.title).into());
        }
        let ui_weak = ui_handle_collection.clone();
        let tracks_state = Arc::clone(&tracks_for_collection);
        let generation_state = Arc::clone(&generation_for_collection);
        std::thread::spawn(move || {
            let result = fetch_audius_collection_tracks(&collection);
            let tracks = match result {
                Ok(tracks) => tracks,
                Err(error) => {
                    let _ = slint::invoke_from_event_loop(move || {
                        if let Some(ui) = ui_weak.upgrade() {
                            if generation_state.load(Ordering::Acquire) == request_generation {
                                ui.set_online_search_status(error.into());
                            }
                        }
                    });
                    return;
                }
            };
            let tracks_for_ui = tracks;
            let title = collection.title.clone();
            let count = tracks_for_ui.len();
            let _ = slint::invoke_from_event_loop(move || {
                if let Some(ui) = ui_weak.upgrade() {
                    if generation_state.load(Ordering::Acquire) == request_generation {
                        *tracks_state.lock().unwrap() = tracks_for_ui;
                        let rows = unified_tracks_to_slint(&tracks_state.lock().unwrap());
                        ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(rows)));
                        ui.set_selected_online_track_index(-1);
                        ui.set_online_search_status(if count == 0 {
                            format!("{title} · no playable tracks available").into()
                        } else {
                            format!("{title} · {count} tracks").into()
                        });
                    }
                }
            });
        });
    });

    let collections_for_play = Arc::clone(&online_collections);
    let tracks_for_play = Arc::clone(&online_tracks);
    let db_for_collection_play = Arc::clone(&db);
    let player_for_collection_play = Arc::clone(&player);
    let session_for_collection_play = Arc::clone(&active_session_token);
    let entry_for_collection_play = Arc::clone(&active_playing_queue_entry_id);
    let generation_for_collection_play = Arc::clone(&online_search_generation);
    let ui_handle_collection_play = ui.as_weak();
    ui.on_collection_play_clicked(move |idx| {
        let collection = collections_for_play.lock().unwrap().get(idx as usize).cloned();
        let Some(collection) = collection else { return; };
        let Some(ui) = ui_handle_collection_play.upgrade() else { return; };
        if collection.provider == "search" {
            // Albums derived from the current results can be played without a
            // network round trip: filter the already-loaded tracks and replace
            // the queue with them.
            let album = collection.title.trim().to_lowercase();
            let creator = collection.creator.trim().to_lowercase();
            let tracks = tracks_for_play.lock().unwrap().iter()
                .filter(|track| {
                    track.album.as_deref()
                        .map(|value| value.trim().to_lowercase() == album)
                        .unwrap_or(false)
                        && (creator.is_empty() || track.artists.iter().any(|artist| {
                            artist.trim().to_lowercase() == creator
                        }))
                })
                .cloned()
                .collect::<Vec<_>>();
            if !play_queue_from_tracks(
                &ui,
                &player_for_collection_play,
                &db_for_collection_play,
                tracks,
                &session_for_collection_play,
                &entry_for_collection_play,
            ) {
                ui.set_player_state_label(format!("{} · no playable tracks in the current results", collection.title).into());
            }
            return;
        }
        let supports_collection_playback = provider_runtime()
            .adapter(&collection.provider)
            .map(|adapter| adapter.capabilities().collection_playback)
            .unwrap_or(false);
        if !supports_collection_playback {
            ui.set_player_state_label(if collection.provider == "spotify" {
                "Spotify albums and playlists are metadata only in Raptor Music; play a Spotify song to match its audio on YouTube".into()
            } else {
                format!(
                    "{} albums and playlists are metadata only in Raptor Music",
                    collection_provider_label(&collection.provider)
                ).into()
            });
            return;
        }
        let request_generation = generation_for_collection_play.fetch_add(1, Ordering::AcqRel) + 1;
        let request_intent = bump_playback_intent();
        ui.set_online_search_status(format!("Loading {}", collection.title).into());
        ui.set_player_state_label("Loading album".into());
        let ui_weak = ui_handle_collection_play.clone();
        let generation_state = Arc::clone(&generation_for_collection_play);
        let db = Arc::clone(&db_for_collection_play);
        let player = Arc::clone(&player_for_collection_play);
        let session = Arc::clone(&session_for_collection_play);
        let active_entry = Arc::clone(&entry_for_collection_play);
        std::thread::spawn(move || {
            let result = fetch_audius_collection_tracks(&collection);
            let title = collection.title.clone();
            match result {
                Ok(tracks) => {
                    let _ = slint::invoke_from_event_loop(move || {
                        if let Some(ui) = ui_weak.upgrade() {
                            if generation_state.load(Ordering::Acquire) == request_generation
                                && current_playback_intent() == request_intent
                            {
                                if play_queue_from_tracks(
                                    &ui,
                                    &player,
                                    &db,
                                    tracks,
                                    &session,
                                    &active_entry,
                                ) {
                                    ui.set_online_search_status(
                                        format!("{title} · playing").into(),
                                    );
                                }
                            }
                        }
                    });
                }
                Err(error) => {
                    let _ = slint::invoke_from_event_loop(move || {
                        if let Some(ui) = ui_weak.upgrade() {
                            if generation_state.load(Ordering::Acquire) == request_generation {
                                ui.set_online_search_status(format!("{title} · {error}").into());
                                ui.set_player_state_label(
                                    "That album could not be loaded for playback".into(),
                                );
                            }
                        }
                    });
                }
            }
        });
    });

    let artists_for_profile = Arc::clone(&online_artists);
    let tracks_for_profile = Arc::clone(&online_tracks);
    let collections_for_profile = Arc::clone(&online_collections);
    let generation_for_profile = Arc::clone(&online_search_generation);
    let ui_handle_profile = ui.as_weak();
    ui.on_artist_selected(move |idx| {
        let artist = artists_for_profile.lock().unwrap().get(idx as usize).cloned();
        let artist = match artist { Some(artist) => artist, None => return };
        let request_generation = generation_for_profile.fetch_add(1, Ordering::AcqRel) + 1;
        let ui_weak = ui_handle_profile.clone();
        let generation = Arc::clone(&generation_for_profile);
        let collections_state = Arc::clone(&collections_for_profile);
        let tracks_state = Arc::clone(&tracks_for_profile);

        if let Some(ui) = ui_handle_profile.upgrade() {
            ui.set_active_view("artist".into());
            ui.set_artist_profile_name(artist.name.clone().into());
            ui.set_artist_profile_handle(format!("@{}", artist.handle).into());
            ui.set_artist_profile_bio("Loading artist catalog".into());
            ui.set_artist_profile_stats("Loading profile".into());
            ui.set_artist_profile_status("Loading releases and tracks".into());
            ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
            ui.set_online_collection_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
            ui.set_selected_online_track_index(-1);
        }

        if artist.provider == "search" {
            let filtered = tracks_state.lock().unwrap().iter()
                .filter(|track| track.artists.iter().any(|name| {
                    name.trim().eq_ignore_ascii_case(&artist.name)
                }))
                .cloned()
                .collect::<Vec<_>>();
            let mut albums = Vec::new();
            add_derived_albums(&mut albums, &filtered);
            *tracks_state.lock().unwrap() = filtered;
            *collections_state.lock().unwrap() = albums.clone();
            if let Some(ui) = ui_handle_profile.upgrade() {
                let rows = unified_tracks_to_slint(&tracks_state.lock().unwrap());
                let album_rows = albums.iter().map(|album| TrackData {
                    id: album.id.clone().into(),
                    title: album.title.clone().into(),
                    artist: album.creator.clone().into(),
                    album: album.kind.clone().into(),
                    duration: "Open".into(),
                    has_cover: artwork_url_has_cover(album.artwork_url.as_deref()),
                    initial: track_initial(&album.title).into(),
                    cover: load_track_artwork(album.artwork_url.as_deref()),
                }).collect::<Vec<_>>();
                ui.set_artist_profile_bio("Tracks by this artist from the current search results, across every provider.".into());
                ui.set_artist_profile_stats(format!("{} tracks · {} albums", rows.len(), albums.len()).into());
                ui.set_artist_profile_status(if rows.is_empty() {
                    "No other tracks by this artist in the current results".into()
                } else {
                    format!("{} tracks from these search results", rows.len()).into()
                });
                ui.set_online_collection_list(slint::ModelRc::new(slint::VecModel::from(album_rows)));
                ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(rows)));
            }
            return;
        }

        if artist.provider != "audius" && artist.provider != "soundcloud" {
            // Spotify and Bandcamp expose catalog metadata here, not a full
            // in-app artist profile. Show the matching rows already loaded and
            // name the provider as metadata only instead of opening an
            // external page.
            let provider_label = match artist.provider.as_str() {
                "spotify" => "Spotify",
                "bandcamp" => "Bandcamp",
                "youtube" => "YouTube",
                _ => "This provider",
            };
            let filtered = tracks_state.lock().unwrap().iter()
                .filter(|track| track.artists.iter().any(|name| {
                    name.trim().eq_ignore_ascii_case(&artist.name)
                }))
                .cloned()
                .collect::<Vec<_>>();
            let mut albums = Vec::new();
            add_derived_albums(&mut albums, &filtered);
            *tracks_state.lock().unwrap() = filtered;
            *collections_state.lock().unwrap() = albums.clone();
            if let Some(ui) = ui_handle_profile.upgrade() {
                let rows = unified_tracks_to_slint(&tracks_state.lock().unwrap());
                let album_rows = albums.iter().map(|album| TrackData {
                    id: album.id.clone().into(),
                    title: album.title.clone().into(),
                    artist: album.creator.clone().into(),
                    album: album.kind.clone().into(),
                    duration: "Open".into(),
                    has_cover: artwork_url_has_cover(album.artwork_url.as_deref()),
                    initial: track_initial(&album.title).into(),
                    cover: load_track_artwork(album.artwork_url.as_deref()),
                }).collect::<Vec<_>>();
                ui.set_artist_profile_bio(format!(
                    "{provider_label} artist profiles are metadata only in Raptor Music. Showing tracks by this artist from the current search results."
                ).into());
                ui.set_artist_profile_stats(format!("{} tracks · {} albums", rows.len(), albums.len()).into());
                ui.set_artist_profile_status(if rows.is_empty() {
                    format!("{provider_label} metadata only · no other tracks by this artist in the current results")
                } else {
                    format!("{} tracks from these search results · {provider_label} metadata only", rows.len())
                }.into());
                ui.set_online_collection_list(slint::ModelRc::new(slint::VecModel::from(album_rows)));
                ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(rows)));
            }
            return;
        }

        std::thread::spawn(move || {
            let result = fetch_audius_artist_profile(&artist);
            if generation.load(Ordering::Acquire) != request_generation { return; }
            match result {
                Ok(profile) => {
                    let tracks_for_ui = profile.tracks.clone();
                    let albums_for_ui = profile.albums.clone();
                    let album_count = albums_for_ui.len();
                    let bio = profile.bio.clone();
                    let stats = format!("{} tracks · {} followers · {} albums", profile.track_count, profile.follower_count, album_count);
                    let status = if tracks_for_ui.is_empty() {
                        format!("No playable tracks available · {album_count} albums listed")
                    } else {
                        format!("{} tracks available · {} albums listed", tracks_for_ui.len(), album_count)
                    };
                    let _ = slint::invoke_from_event_loop(move || {
                        if let Some(ui) = ui_weak.upgrade() {
                            if generation.load(Ordering::Acquire) == request_generation {
                                *tracks_state.lock().unwrap() = tracks_for_ui.clone();
                                *collections_state.lock().unwrap() = albums_for_ui.clone();
                                ui.set_artist_profile_name(profile.name.into());
                                ui.set_artist_profile_handle(format!("@{}", profile.handle).into());
                                ui.set_artist_profile_bio(bio.into());
                                ui.set_artist_profile_stats(stats.into());
                                ui.set_artist_profile_status(status.into());
                                // TrackData contains slint::Image which is not Send, so build it here.
                                let album_rows = albums_for_ui.iter().map(|album| TrackData {
                                    id: album.id.clone().into(),
                                    title: album.title.clone().into(),
                                    artist: album.creator.clone().into(),
                                    album: album.kind.clone().into(),
                                    duration: "Open".into(),
                                    has_cover: artwork_url_has_cover(album.artwork_url.as_deref()),
                                    initial: track_initial(&album.title).into(),
                                    cover: load_track_artwork(album.artwork_url.as_deref()),
                                }).collect::<Vec<_>>();
                                let rows = unified_tracks_to_slint(&tracks_for_ui);
                                ui.set_online_collection_list(slint::ModelRc::new(slint::VecModel::from(album_rows)));
                                ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(rows)));
                            }
                        }
                    });
                }
                Err(error) => {
                    let _ = slint::invoke_from_event_loop(move || {
                        if let Some(ui) = ui_weak.upgrade() {
                            if generation.load(Ordering::Acquire) == request_generation {
                                ui.set_artist_profile_bio("Artist information is temporarily unavailable.".into());
                                ui.set_artist_profile_stats("".into());
                                ui.set_artist_profile_status(format!("Could not load this artist's catalog: {error}").into());
                            }
                        }
                    });
                }
            }
        });
    });

    let ui_handle_qselect = ui.as_weak();
    let selected_id_for_queue = Arc::clone(&selected_track_id);
    ui.on_queue_selected(move |qidx| {
        if let Some(ui) = ui_handle_qselect.upgrade() {
            // Selecting a queue row is also the one-tap play gesture. Clear
            // any track selected in the library/search lists so the play
            // button resolves the queue row the user just clicked.
            ui.set_selected_track_index(-1);
            ui.set_selected_online_track_index(-1);
            *selected_id_for_queue.lock().unwrap() = None;
            ui.set_selected_queue_index(qidx);
        }
    });

    let db_for_playlist_select = Arc::clone(&db);
    let ui_handle_playlist_select = ui.as_weak();
    ui.on_playlist_selected(move |pidx| {
        if let Some(ui) = ui_handle_playlist_select.upgrade() {
            ui.set_selected_playlist_index(pidx);
            ui.set_selected_track_index(-1);
            ui.set_active_view("playlist".into());
            refresh_playlist_detail(&ui, &db_for_playlist_select);
        }
    });

    let db_for_playlist_create = Arc::clone(&db);
    let ui_handle_playlist_create = ui.as_weak();
    ui.on_create_playlist_clicked(move || {
        let ui = match ui_handle_playlist_create.upgrade() {
            Some(ui) => ui,
            None => return,
        };
        let name = ui.get_new_playlist_name().to_string();
        if name.trim().is_empty() {
            ui.set_player_state_label("Enter a playlist name".into());
            return;
        }
        if db_for_playlist_create.lock().unwrap().create_playlist(name.trim(), None).is_ok() {
            ui.set_new_playlist_name("".into());
            refresh_playlist_list(&ui, &db_for_playlist_create);
            ui.set_player_state_label("Playlist created".into());
        }
    });

    let db_for_playlist_rename = Arc::clone(&db);
    let ui_handle_playlist_rename = ui.as_weak();
    ui.on_rename_playlist_clicked(move || {
        let ui = match ui_handle_playlist_rename.upgrade() {
            Some(ui) => ui,
            None => return,
        };
        let index = ui.get_selected_playlist_index();
        let name = ui.get_rename_playlist_name().trim().to_string();
        if index < 0 {
            ui.set_player_state_label("Select a playlist to rename".into());
            return;
        }
        if name.is_empty() {
            ui.set_player_state_label("Enter a new playlist name".into());
            return;
        }
        let playlist = db_for_playlist_rename.lock().unwrap()
            .get_playlists().unwrap_or_default()
            .get(index as usize).cloned();
        let Some(playlist) = playlist else { return };
        let result = db_for_playlist_rename.lock().unwrap().rename_playlist(playlist.id, &name);
        match result {
            Ok(()) => {
                ui.set_rename_playlist_name("".into());
                refresh_playlist_list(&ui, &db_for_playlist_rename);
                refresh_playlist_detail(&ui, &db_for_playlist_rename);
                refresh_home_sections(&ui, &db_for_playlist_rename);
                ui.set_player_state_label(format!("Renamed playlist to {name}").into());
            }
            Err(error) => ui.set_player_state_label(format!("Could not rename playlist: {error}").into()),
        }
    });

    let db_for_playlist_delete = Arc::clone(&db);
    let ui_handle_playlist_delete = ui.as_weak();
    ui.on_delete_playlist_clicked(move || {
        let ui = match ui_handle_playlist_delete.upgrade() {
            Some(ui) => ui,
            None => return,
        };
        let index = ui.get_selected_playlist_index();
        if index < 0 {
            ui.set_player_state_label("Select a playlist to delete".into());
            return;
        }
        let playlist = db_for_playlist_delete.lock().unwrap()
            .get_playlists().unwrap_or_default()
            .get(index as usize).cloned();
        let Some(playlist) = playlist else { return };
        match db_for_playlist_delete.lock().unwrap().delete_playlist(playlist.id) {
            Ok(()) => {
                ui.set_selected_playlist_index(-1);
                ui.set_playlist_detail_name("".into());
                ui.set_playlist_track_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
                ui.set_active_view("home".into());
                refresh_playlist_list(&ui, &db_for_playlist_delete);
                refresh_home_sections(&ui, &db_for_playlist_delete);
                ui.set_player_state_label(format!("Deleted playlist {}", playlist.name).into());
            }
            Err(error) => ui.set_player_state_label(format!("Could not delete playlist: {error}").into()),
        }
    });

    let db_for_playlist_add = Arc::clone(&db);
    let selected_id_for_playlist_add = Arc::clone(&selected_track_id);
    let ui_handle_playlist_add = ui.as_weak();
    ui.on_add_to_playlist_clicked(move || {
        let ui = match ui_handle_playlist_add.upgrade() {
            Some(ui) => ui,
            None => return,
        };
        let selected_id = *selected_id_for_playlist_add.lock().unwrap();
        let playlist_index = ui.get_selected_playlist_index();
        let db_lock = db_for_playlist_add.lock().unwrap();
        // Unified rows include online search results; the old get_all_tracks()
        // path only saw the legacy local table and silently rejected them.
        let tracks = db_lock.get_all_unified_tracks().unwrap_or_default();
        let playlists = db_lock.get_playlists().unwrap_or_default();
        if selected_id.is_none() || playlist_index < 0 {
            ui.set_player_state_label("Select a track and playlist".into());
            return;
        }
        let added = if let (Some(track), Some(playlist)) = (
            tracks.iter().find(|track| Some(track.id) == selected_id),
            playlists.get(playlist_index as usize),
        ) {
            match db_lock.add_track_to_playlist(playlist.id, track.id) {
                Ok(()) => Some((track.title.clone(), playlist.name.clone())),
                Err(error) => {
                    ui.set_player_state_label(format!("Could not add this track: {error}").into());
                    None
                }
            }
        } else {
            None
        };
        // Drop the connection lock before rebuilding the sidebar: the refresh
        // reads the same database and would deadlock while this handler holds it.
        drop(db_lock);
        if let Some((title, name)) = added {
            refresh_playlist_list(&ui, &db_for_playlist_add);
            refresh_playlist_detail(&ui, &db_for_playlist_add);
            refresh_home_sections(&ui, &db_for_playlist_add);
            ui.set_player_state_label(format!("Added {title} to {name}").into());
        }
    });

    // A playlist row is a one-tap play gesture in the redesigned detail view.
    let db_for_playlist_track = Arc::clone(&db);
    let player_for_playlist_track = Arc::clone(&player);
    let session_for_playlist_track = Arc::clone(&active_session_token);
    let entry_for_playlist_track = Arc::clone(&active_playing_queue_entry_id);
    let selected_id_for_playlist_track = Arc::clone(&selected_track_id);
    let ui_handle_playlist_track = ui.as_weak();
    ui.on_playlist_track_selected(move |index| {
        let ui = match ui_handle_playlist_track.upgrade() {
            Some(ui) => ui,
            None => return,
        };
        let playlist_index = ui.get_selected_playlist_index();
        if playlist_index < 0 {
            return;
        }
        let track = {
            let db_lock = db_for_playlist_track.lock().unwrap();
            let playlists = db_lock.get_playlists().unwrap_or_default();
            let Some(playlist) = playlists.get(playlist_index as usize) else { return; };
            let ids = db_lock.get_playlist_tracks(playlist.id).unwrap_or_default()
                .into_iter().map(|track| track.id).collect::<Vec<_>>();
            let Some(track_id) = ids.get(index.max(0) as usize).copied() else { return; };
            *selected_id_for_playlist_track.lock().unwrap() = Some(track_id);
            db_lock.get_unified_track(track_id).ok().flatten()
        };
        if let Some(track) = track {
            play_from_home(
                &ui,
                &player_for_playlist_track,
                &db_for_playlist_track,
                track,
                &session_for_playlist_track,
                &entry_for_playlist_track,
            );
        }
    });

    let db_for_playlist_load = Arc::clone(&db);
    let player_for_playlist_load = Arc::clone(&player);
    let session_for_playlist_load = Arc::clone(&active_session_token);
    let entry_for_playlist_load = Arc::clone(&active_playing_queue_entry_id);
    let ui_handle_playlist_load = ui.as_weak();
    ui.on_load_playlist_clicked(move || {
        let ui = match ui_handle_playlist_load.upgrade() {
            Some(ui) => ui,
            None => return,
        };
        let playlist_index = ui.get_selected_playlist_index();
        if playlist_index < 0 {
            ui.set_player_state_label("Select a playlist".into());
            return;
        }
        // Load the queue and start its first track. The button and the home
        // shelf cards both say "play", so stopping at a populated queue
        // would look like the playlist never started.
        let (first_track, first_entry, saved) = {
            let db_lock = db_for_playlist_load.lock().unwrap();
            let playlists = db_lock.get_playlists().unwrap_or_default();
            let playlist = match playlists.get(playlist_index as usize) {
                Some(playlist) => playlist,
                None => return,
            };
            let tracks = db_lock.get_playlist_tracks(playlist.id).unwrap_or_default();
            if tracks.is_empty() {
                drop(db_lock);
                ui.set_player_state_label("This playlist has no tracks yet".into());
                return;
            }
            let first_legacy = tracks.first().cloned();
            let queue = tracks.into_iter().enumerate().map(|(position, track)| QueueEntry {
                queue_entry_id: Uuid::new_v4(),
                track_id: track.id,
                position: position as i32,
            }).collect::<Vec<_>>();
            let first_entry = queue[0].queue_entry_id;
            let saved = db_lock.save_queue(&queue).is_ok();
            if saved {
                remember_recent_playlist(&db_lock, playlist.id);
            }
            let first_track = db_lock.get_unified_track(queue[0].track_id).ok().flatten()
                .or_else(|| first_legacy.as_ref().map(raptor_library::normalize_legacy_track));
            (first_track, first_entry, saved)
        };
        if !saved {
            ui.set_player_state_label("Could not load that playlist".into());
            return;
        }
        if let Some(token) = session_for_playlist_load.lock().unwrap().take() {
            player_for_playlist_load.stop(token);
        }
        *entry_for_playlist_load.lock().unwrap() = None;
        refresh_queue_list(&ui, &db_for_playlist_load);
        refresh_home_sections(&ui, &db_for_playlist_load);
        ui.set_selected_queue_index(0);
        ui.set_playing_queue_index(-1);
        if let Some(track) = first_track {
            play_track_now(
                &ui,
                &player_for_playlist_load,
                &db_for_playlist_load,
                track,
                first_entry,
                Uuid::new_v4(),
                &session_for_playlist_load,
                &entry_for_playlist_load,
            );
        } else {
            ui.set_player_state_label("Playlist loaded, but its first track is unavailable".into());
        }
    });

    let db_for_recent_playlist = Arc::clone(&db);
    let ui_handle_recent_playlist = ui.as_weak();
    ui.on_recent_playlist_selected(move |index| {
        let ui = match ui_handle_recent_playlist.upgrade() {
            Some(ui) => ui,
            None => return,
        };
        let playlist_id = recent_playlists(&db_for_recent_playlist).get(index as usize)
            .map(|playlist| playlist.id);
        let Some(playlist_id) = playlist_id else { return };
        let position = db_for_recent_playlist.lock().unwrap()
            .get_playlists().unwrap_or_default().iter()
            .position(|playlist| playlist.id == playlist_id);
        if let Some(position) = position {
            ui.set_selected_playlist_index(position as i32);
            ui.invoke_load_playlist_clicked();
        }
    });

    let db_for_next = Arc::clone(&db);
    let failed_for_next = Arc::clone(&failed_queue_entries);
    let ui_handle_next = ui.as_weak();
    ui.on_next_clicked(move || {
        let ui = match ui_handle_next.upgrade() {
            Some(ui) => ui,
            None => return,
        };
        let queue = db_for_next.lock().unwrap().get_queue().unwrap_or_default();
        if queue.is_empty() {
            return;
        }
        let base = if ui.get_playing_queue_index() >= 0 {
            ui.get_playing_queue_index()
        } else {
            ui.get_selected_queue_index()
        };
        // Next skips rows that failed in this run and stops at the last row.
        let cursor = if base < 0 { None } else { Some(base as usize) };
        let failed = failed_for_next.lock().map(|set| set.clone()).unwrap_or_default();
        let mut manager = queue_manager_for(&queue, cursor, &failed);
        if let Some(next) = manager.next_manual() {
            ui.set_selected_queue_index(next as i32);
            ui.invoke_play_clicked();
        }
    });

    let db_for_previous = Arc::clone(&db);
    let failed_for_previous = Arc::clone(&failed_queue_entries);
    let player_for_previous = Arc::clone(&player);
    let ui_handle_previous = ui.as_weak();
    ui.on_previous_clicked(move || {
        let ui = match ui_handle_previous.upgrade() {
            Some(ui) => ui,
            None => return,
        };
        let queue = db_for_previous.lock().unwrap().get_queue().unwrap_or_default();
        if queue.is_empty() {
            return;
        }
        let playing = ui.get_playing_queue_index();
        let base = if playing >= 0 {
            playing
        } else {
            ui.get_selected_queue_index()
        };
        if base < 0 {
            return;
        }
        let position = player_for_previous.get_position_secs();
        let failed = failed_for_previous.lock().map(|set| set.clone()).unwrap_or_default();
        if let Some(target) = previous_queue_target(
            &queue,
            base as usize,
            position as f64,
            3.0,
            &failed,
        ) {
            ui.set_selected_queue_index(target as i32);
            ui.invoke_play_clicked();
        }
    });

    let db_for_remove_queue = Arc::clone(&db);
    let player_for_remove_queue = Arc::clone(&player);
    let session_for_remove_queue = Arc::clone(&active_session_token);
    let entry_for_remove_queue = Arc::clone(&active_playing_queue_entry_id);
    let ui_handle_remove_queue = ui.as_weak();
    ui.on_remove_queue_clicked(move || {
        let ui = match ui_handle_remove_queue.upgrade() {
            Some(ui) => ui,
            None => return,
        };
        let selected = ui.get_selected_queue_index();
        if selected < 0 {
            return;
        }
        let mut queue = db_for_remove_queue.lock().unwrap().get_queue().unwrap_or_default();
        if (selected as usize) >= queue.len() {
            return;
        }
        let playing_index = ui.get_playing_queue_index();
        let removed = queue.remove(selected as usize);
        for (position, entry) in queue.iter_mut().enumerate() {
            entry.position = position as i32;
        }
        if *entry_for_remove_queue.lock().unwrap() == Some(removed.queue_entry_id) {
            if let Some(token) = session_for_remove_queue.lock().unwrap().take() {
                player_for_remove_queue.stop(token);
            }
            *entry_for_remove_queue.lock().unwrap() = None;
            ui.set_playing_queue_index(-1);
            ui.set_player_state_label("Idle".into());
        } else if playing_index > selected {
            ui.set_playing_queue_index(playing_index - 1);
        }
        if db_for_remove_queue.lock().unwrap().save_queue(&queue).is_ok() {
            refresh_queue_list(&ui, &db_for_remove_queue);
            ui.set_selected_queue_index(-1);
        }
    });

    let db_for_clear_queue = Arc::clone(&db);
    let player_for_clear_queue = Arc::clone(&player);
    let session_for_clear_queue = Arc::clone(&active_session_token);
    let entry_for_clear_queue = Arc::clone(&active_playing_queue_entry_id);
    let ui_handle_clear_queue = ui.as_weak();
    ui.on_clear_queue_clicked(move || {
        let ui = match ui_handle_clear_queue.upgrade() {
            Some(ui) => ui,
            None => return,
        };
        let queue = db_for_clear_queue.lock().unwrap().get_queue().unwrap_or_default();
        if queue.is_empty() {
            return;
        }
        if entry_for_clear_queue.lock().unwrap().take().is_some() {
            if let Some(token) = session_for_clear_queue.lock().unwrap().take() {
                player_for_clear_queue.stop(token);
            }
            ui.set_player_state_label("Queue cleared · playback stopped".into());
        } else {
            ui.set_player_state_label("Queue cleared".into());
        }
        if db_for_clear_queue.lock().unwrap().save_queue(&[]).is_ok() {
            ui.set_playing_queue_index(-1);
            ui.set_selected_queue_index(-1);
            refresh_queue_list(&ui, &db_for_clear_queue);
        } else {
            ui.set_player_state_label("Could not clear the queue".into());
        }
    });

    let db_for_add = Arc::clone(&db);
    let selected_id_for_queue_add = Arc::clone(&selected_track_id);
    let ui_handle_add = ui.as_weak();
    ui.on_add_to_queue_clicked(move || {
        let ui = match ui_handle_add.upgrade() {
            Some(u) => u,
            None => return,
        };
        let selected_id = *selected_id_for_queue_add.lock().unwrap();
        let Some(selected_id) = selected_id else {
            ui.set_player_state_label("Select a track to add to the queue".into());
            return;
        };
        let db_lock = db_for_add.lock().unwrap();
        let Some(track) = db_lock.get_unified_track(selected_id).ok().flatten() else {
            ui.set_player_state_label("That track is no longer in your library".into());
            return;
        };
        let mut current_queue = db_lock.get_queue().unwrap_or_default();
        current_queue.push(QueueEntry {
            queue_entry_id: Uuid::new_v4(),
            track_id: track.id,
            position: current_queue.len() as i32,
        });
        let saved = db_lock.save_queue(&current_queue).is_ok();
        drop(db_lock);
        if saved {
            refresh_queue_list(&ui, &db_for_add);
            ui.set_player_state_label(format!("Added {} to the queue", track.title).into());
        } else {
            ui.set_player_state_label("Could not add this track to the queue".into());
        }
    });

    let db_for_track_menu = Arc::clone(&db);
    let player_for_track_menu = Arc::clone(&player);
    let session_for_track_menu = Arc::clone(&active_session_token);
    let active_entry_for_track_menu = Arc::clone(&active_playing_queue_entry_id);
    let online_for_track_menu = Arc::clone(&online_tracks);
    let episodes_for_track_menu = Arc::clone(&online_podcast_episodes);
    let ui_handle_track_menu = ui.as_weak();
    ui.on_track_menu_action(move |track_id, action, target_index| {
        let ui = match ui_handle_track_menu.upgrade() { Some(ui) => ui, None => return };
        let Ok(track_uuid) = Uuid::parse_str(track_id.trim()) else {
            ui.set_player_state_label("That track is no longer available".into());
            return;
        };
        // Actions are keyed by the track's stable UUID. Rows can be reordered
        // or replaced by a background search, so a row index would act on the
        // wrong song. The target index is only used for queue rows, where the
        // same track can legitimately appear more than once.
        let (track, queue_index) = {
            let db_lock = db_for_track_menu.lock().unwrap();
            let track = db_lock.get_unified_track(track_uuid).ok().flatten()
                .or_else(|| online_for_track_menu.lock().unwrap().iter()
                    .find(|track| track.id == track_uuid).cloned())
                .or_else(|| episodes_for_track_menu.lock().unwrap().iter()
                    .find(|track| track.id == track_uuid).cloned());
            let queue = db_lock.get_queue().unwrap_or_default();
            let queue_index = if action == "play" || action == "remove"
                || action == "queue-up" || action == "queue-down"
            {
                let requested = target_index.max(-1) as usize;
                if target_index >= 0 && requested < queue.len()
                    && queue[requested].track_id == track_uuid {
                    Some(requested)
                } else {
                    queue.iter().position(|entry| entry.track_id == track_uuid)
                }
            } else {
                None
            };
            (track, queue_index)
        };
        let Some(track) = track else {
            ui.set_player_state_label("That track is no longer available".into());
            return;
        };

        if action == "radio" {
            if is_podcast_track(&track) {
                ui.set_player_state_label(
                    "Podcasts play in order; start the show from its episode list".into(),
                );
                return;
            }
            // "Start song radio" replaces the queue with the seed plus similar
            // tracks and starts the seed immediately. It is a playback action,
            // not another search, so no external page or player is involved.
            ui.set_player_state_label("Starting radio".into());
            let request_intent = bump_playback_intent();
            let seed = track;
            let db = Arc::clone(&db_for_track_menu);
            let player = Arc::clone(&player_for_track_menu);
            let session = Arc::clone(&session_for_track_menu);
            let active_entry = Arc::clone(&active_entry_for_track_menu);
            let ui_weak = ui.as_weak();
            std::thread::spawn(move || {
                let mut tracks = vec![seed.clone()];
                tracks.extend(radio_tracks_for_seed(&seed, &db));
                let _ = slint::invoke_from_event_loop(move || {
                    if let Some(ui) = ui_weak.upgrade() {
                        if current_playback_intent() != request_intent {
                            return;
                        }
                        play_queue_from_tracks(&ui, &player, &db, tracks, &session, &active_entry);
                    }
                });
            });
            return;
        }

        if action == "artist" || action == "album" {
            let query = if action == "artist" {
                track.artists.join(", ")
            } else {
                track.album.clone().unwrap_or_default()
            };
            if query.trim().is_empty() {
                ui.set_player_state_label("No artist or album metadata is available for this track".into());
                return;
            }
            ui.set_active_view("home".into());
            ui.set_search_query(query.clone().into());
            ui.invoke_search_changed(query.into());
            return;
        }

        if action == "play" {
            if let Some(queue_index) = queue_index {
                let queue_entry_id = {
                    let db_lock = db_for_track_menu.lock().unwrap();
                    db_lock.get_queue().unwrap_or_default()
                        .get(queue_index)
                        .filter(|entry| entry.track_id == track.id)
                        .map(|entry| entry.queue_entry_id)
                };
                if let Some(queue_entry_id) = queue_entry_id {
                    play_track_now(
                        &ui,
                        &player_for_track_menu,
                        &db_for_track_menu,
                        track,
                        queue_entry_id,
                        Uuid::new_v4(),
                        &session_for_track_menu,
                        &active_entry_for_track_menu,
                    );
                }
                return;
            }
            let entry_id = Uuid::new_v4();
            let mut selected_queue = None;
            {
                let db_lock = db_for_track_menu.lock().unwrap();
                let saved = db_lock.upsert_unified_track(&track).is_ok();
                if saved {
                    let mut queue = db_lock.get_queue().unwrap_or_default();
                    queue.push(QueueEntry {
                        queue_entry_id: entry_id,
                        track_id: track.id,
                        position: queue.len() as i32,
                    });
                    if db_lock.save_queue(&queue).is_ok() {
                        selected_queue = Some((queue.len() - 1) as i32);
                    }
                }
            }
            if let Some(qidx) = selected_queue {
                refresh_queue_list(&ui, &db_for_track_menu);
                ui.set_selected_queue_index(qidx);
            }
            let session_token = Uuid::new_v4();
            play_track_now(
                &ui,
                &player_for_track_menu,
                &db_for_track_menu,
                track,
                entry_id,
                session_token,
                &session_for_track_menu,
                &active_entry_for_track_menu,
            );
            return;
        }

        if action == "queue-up" || action == "queue-down" {
            let Some(queue_index) = queue_index else { return };
            let mut queue = db_for_track_menu.lock().unwrap().get_queue().unwrap_or_default();
            if queue_index >= queue.len() {
                return;
            }
            let target = queue_index as i32 + if action == "queue-up" { -1 } else { 1 };
            if target < 0 || target >= queue.len() as i32 {
                ui.set_player_state_label(
                    "That song is already at the edge of the queue".into());
                return;
            }
            queue.swap(queue_index, target as usize);
            for (position, entry) in queue.iter_mut().enumerate() {
                entry.position = position as i32;
            }
            let saved = db_for_track_menu.lock().unwrap().save_queue(&queue).is_ok();
            if !saved {
                refresh_queue_list(&ui, &db_for_track_menu);
                ui.set_player_state_label("Could not reorder the queue".into());
                return;
            }
            let active_entry_id = *active_entry_for_track_menu.lock().unwrap();
            let playing_index = active_entry_id
                .and_then(|id| queue.iter().position(|entry| entry.queue_entry_id == id))
                .map(|position| position as i32)
                .unwrap_or(-1);
            refresh_queue_list(&ui, &db_for_track_menu);
            ui.set_playing_queue_index(playing_index);
            ui.set_selected_queue_index(target);
            ui.set_player_state_label("Queue order updated".into());
            return;
        }

        if action == "remove" {
            let Some(queue_index) = queue_index else { return };
            let mut queue = db_for_track_menu.lock().unwrap().get_queue().unwrap_or_default();
            if queue_index >= queue.len() {
                return;
            }
            let removed = queue.remove(queue_index);
            for (position, entry) in queue.iter_mut().enumerate() {
                entry.position = position as i32;
            }
            let saved = db_for_track_menu.lock().unwrap().save_queue(&queue).is_ok();
            if !saved {
                refresh_queue_list(&ui, &db_for_track_menu);
                ui.set_player_state_label("Could not remove that queue entry".into());
                return;
            }
            let was_playing = *active_entry_for_track_menu.lock().unwrap() == Some(removed.queue_entry_id);
            if was_playing {
                if let Some(token) = session_for_track_menu.lock().unwrap().take() {
                    player_for_track_menu.stop(token);
                }
                *active_entry_for_track_menu.lock().unwrap() = None;
                ui.set_playing_queue_index(-1);
                ui.set_player_state_label("Removed the playing track from the queue".into());
            } else if ui.get_playing_queue_index() > queue_index as i32 {
                ui.set_playing_queue_index(ui.get_playing_queue_index() - 1);
            }
            ui.set_selected_queue_index(-1);
            refresh_queue_list(&ui, &db_for_track_menu);
            return;
        }

        // Playlist rows carry their own ordering actions, so the user does
        // not have to select a row (which also starts playback) first.
        if action == "playlist-remove" || action == "playlist-up" || action == "playlist-down" {
            let playlist_index = ui.get_selected_playlist_index();
            if playlist_index < 0 {
                ui.set_player_state_label("Open a playlist first".into());
                return;
            }
            let db_lock = db_for_track_menu.lock().unwrap();
            let playlist = db_lock.get_playlists().unwrap_or_default()
                .get(playlist_index as usize).cloned();
            let Some(playlist) = playlist else { return; };
            // Use the row the ⋮ was clicked on, not the track id. A playlist
            // may legally contain the same track twice, and a track-id lookup
            // would always edit the first copy.
            let row = target_index.max(-1);
            if row < 0 {
                ui.set_player_state_label("Reopen the playlist and try again".into());
                return;
            }
            let result: Result<bool, String> = if action == "playlist-remove" {
                db_lock.remove_track_from_playlist(playlist.id, row)
                    .map(|()| true)
                    .map_err(|error| error.to_string())
            } else {
                let offset = if action == "playlist-up" { -1 } else { 1 };
                db_lock.move_track_in_playlist(playlist.id, row, row + offset)
                    .map(|()| true)
                    .map_err(|error| error.to_string())
            };
            drop(db_lock);
            match result {
                Ok(true) => {
                    refresh_playlist_detail(&ui, &db_for_track_menu);
                    ui.set_player_state_label(if action == "playlist-remove" {
                        format!("Removed {} from {}", track.title, playlist.name).into()
                    } else {
                        "Playlist order updated".into()
                    });
                }
                Ok(false) => ui.set_player_state_label(
                    "That track is already at the edge of the playlist".into()),
                Err(error) if error.contains("out of range") => ui.set_player_state_label(
                    "That track is already at the edge of the playlist".into()),
                Err(error) => ui.set_player_state_label(
                    format!("Could not update playlist: {error}").into()),
            }
            return;
        }

        let db_lock = db_for_track_menu.lock().unwrap();
        if action == "library" {
            let result = db_lock.upsert_unified_track(&track);
            drop(db_lock);
            if result.is_ok() {
                ui.set_player_state_label(format!("Saved {} to your library", track.title).into());
            } else {
                ui.set_player_state_label("Could not save this track to your library".into());
            }
            return;
        }
        // Every other action stores the track first. A queue or playlist row
        // that points at a missing track is invisible after a refresh, which
        // is what made online results look added but never appear.
        if db_lock.upsert_unified_track(&track).is_err() {
            drop(db_lock);
            ui.set_player_state_label("Could not save this track".into());
            return;
        }
        let result = if action == "queue" {
            let mut queue = db_lock.get_queue().unwrap_or_default();
            queue.push(QueueEntry { queue_entry_id: Uuid::new_v4(), track_id: track.id, position: queue.len() as i32 });
            db_lock.save_queue(&queue).map(|()| String::new())
        } else if action == "next" {
            let mut queue = db_lock.get_queue().unwrap_or_default();
            let insert_at = (ui.get_playing_queue_index() + 1).max(0) as usize;
            let insert_at = insert_at.min(queue.len());
            queue.insert(insert_at, QueueEntry {
                queue_entry_id: Uuid::new_v4(),
                track_id: track.id,
                position: insert_at as i32,
            });
            for (position, entry) in queue.iter_mut().enumerate() {
                entry.position = position as i32;
            }
            db_lock.save_queue(&queue).map(|()| String::new())
        } else if action == "playlist" {
            let playlists = db_lock.get_playlists().unwrap_or_default();
            match playlists.get(target_index.max(0) as usize) {
                Some(playlist) => db_lock.add_track_to_playlist(playlist.id, track.id)
                    .map(|()| playlist.name.clone()),
                None => return,
            }
        } else {
            return;
        };
        drop(db_lock);
        match result {
            Ok(playlist_name) => match action.as_str() {
                "queue" => {
                    refresh_queue_list(&ui, &db_for_track_menu);
                    ui.set_player_state_label(format!("Added {} to the queue", track.title).into());
                }
                "next" => {
                    refresh_queue_list(&ui, &db_for_track_menu);
                    ui.set_player_state_label(format!("{} will play next", track.title).into());
                }
                "playlist" => {
                    refresh_playlist_list(&ui, &db_for_track_menu);
                    refresh_playlist_detail(&ui, &db_for_track_menu);
                    ui.set_player_state_label(format!("Added {} to {}", track.title, playlist_name).into());
                }
                _ => {}
            },
            Err(error) => {
                ui.set_player_state_label(format!("Could not update your music collection: {error}").into());
            }
        }
    });

    let player_for_volume = Arc::clone(&player);
    let db_for_volume = Arc::clone(&db);
    ui.on_volume_changed(move |volume| {
        let volume = (volume as f32).clamp(0.0, 1.5);
        player_for_volume.set_volume(volume);
        if let Ok(db_lock) = db_for_volume.lock() {
            let _ = db_lock.set_state_value("player_volume", &format!("{volume:.3}"));
        }
    });

    let player_for_balance = Arc::clone(&player);
    let db_for_balance = Arc::clone(&db);
    ui.on_balance_changed(move |balance| {
        let balance = (balance as f32).clamp(-1.0, 1.0);
        player_for_balance.set_balance(balance);
        if let Ok(db_lock) = db_for_balance.lock() {
            let _ = db_lock.set_state_value("player_balance", &format!("{balance:.3}"));
        }
    });

    let autoplay_for_toggle = Arc::clone(&autoplay_setting);
    let db_for_autoplay = Arc::clone(&db);
    ui.on_autoplay_changed(move |enabled| {
        autoplay_for_toggle.store(enabled, Ordering::Release);
        if !enabled {
            // Disabling autoplay must also cancel a radio search that already
            // started while the previous setting was on.
            bump_playback_intent();
        }
        if let Ok(db_lock) = db_for_autoplay.lock() {
            let _ = db_lock.set_state_value("player_autoplay", if enabled { "true" } else { "false" });
        }
    });

    let player_for_tone = Arc::clone(&player);
    let db_for_tone = Arc::clone(&db);
    ui.on_tone_changed(move |band, value| {
        let value = (value as f32).clamp(-12.0, 12.0);
        let band = band.as_str();
        player_for_tone.set_tone_band(band, value);
        let key = match band {
            "bass" => "player_tone_bass",
            "mid" => "player_tone_mid",
            "treble" => "player_tone_treble",
            _ => return,
        };
        if let Ok(db_lock) = db_for_tone.lock() {
            let _ = db_lock.set_state_value(key, &format!("{value:.3}"));
        }
    });

    let db_for_play = Arc::clone(&db);
    let player_for_play = Arc::clone(&player);
    let ui_handle_play = ui.as_weak();
    let manual_stopped_for_play = Arc::clone(&manual_stopped);
    let session_token_for_play = Arc::clone(&active_session_token);
    let active_entry_for_play = Arc::clone(&active_playing_queue_entry_id);
    let selected_id_for_play = Arc::clone(&selected_track_id);
    let online_tracks_for_play = Arc::clone(&online_tracks);

    ui.on_play_clicked(move || {
        let ui = match ui_handle_play.upgrade() {
            Some(u) => u,
            None => return,
        };
        // A Play press is a newer playback intent than any pending background
        // radio or album request, even if this press ends up pausing.
        bump_playback_intent();
        let direct_selection = ui.get_selected_online_track_index() >= 0 || ui.get_selected_track_index() >= 0;
        let selection_changed = ui.get_selected_queue_index() != ui.get_playing_queue_index();
        if !direct_selection {
        match player_for_play.get_state() {
            PlayerState::Playing if !selection_changed => {
                if let Some(token) = *session_token_for_play.lock().unwrap() {
                    bump_playback_intent();
                    player_for_play.pause(token);
                    return;
                }
            }
            PlayerState::Paused if !selection_changed => {
                if let Some(token) = *session_token_for_play.lock().unwrap() {
                    bump_playback_intent();
                    player_for_play.resume(token);
                    return;
                }
            }
            _ => {}
        }
        }
        manual_stopped_for_play.store(false, Ordering::Release);

        let (_, _, target_queue_entry_id, target_track) = {
            let db_lock = db_for_play.lock().unwrap();
            let queue_entries = db_lock.get_queue().unwrap_or_default();
            // The queue resolves every row through UnifiedTrack before the
            // row is handed to the playback engine.
            let all_tracks = db_lock.get_all_unified_tracks().unwrap_or_default();

            if direct_selection {
                let selected_id = *selected_id_for_play.lock().unwrap();
                // Online results are normally saved to the library first, but
                // playback must not depend on that write succeeding. Fall back
                // to the live search results when the database has no row yet.
                let track = all_tracks.iter().find(|track| Some(track.id) == selected_id).cloned()
                    .or_else(|| online_tracks_for_play.lock().unwrap().iter()
                        .find(|track| Some(track.id) == selected_id).cloned());
                let Some(track) = track else {
                    ui.set_player_state_label("Select a track first".into());
                    return;
                };
                // Pressing Play again on the song that is already playing
                // must pause it rather than restart it and append a duplicate
                // queue row. The selected search/library row can outlive the
                // active queue entry, so compare track ids, not row indexes.
                let mut queue = queue_entries;
                let active_entry_id = *active_entry_for_play.lock().unwrap();
                let active_track_id = active_entry_id.and_then(|active_id| {
                    queue.iter()
                        .find(|entry| entry.queue_entry_id == active_id)
                        .map(|entry| entry.track_id)
                });
                if active_track_id == Some(track.id) {
                    if let Some(token) = *session_token_for_play.lock().unwrap() {
                        match player_for_play.get_state() {
                            PlayerState::Playing => {
                                bump_playback_intent();
                                player_for_play.pause(token);
                                return;
                            }
                            PlayerState::Paused => {
                                bump_playback_intent();
                                player_for_play.resume(token);
                                return;
                            }
                            _ => {}
                        }
                    }
                }
                // A search result is a "play this now" action, not an append
                // to the queue from some earlier session. Replacing the queue
                // makes the new song continue into radio instead of whatever
                // was queued hours ago. The song menu's Add to queue remains
                // the way to append without replacing.
                let selected_online = ui.get_selected_online_track_index() >= 0;
                let entry = if selected_online {
                    let entry = QueueEntry {
                        queue_entry_id: Uuid::new_v4(),
                        track_id: track.id,
                        position: 0,
                    };
                    if db_lock.save_queue(&[entry.clone()]).is_err() {
                        ui.set_player_state_label("Could not start this track".into());
                        return;
                    }
                    ui.set_selected_queue_index(0);
                    entry
                } else {
                    // A library row keeps queue-building behaviour: selecting
                    // a track that is already queued plays that row instead
                    // of stacking another copy of the same song.
                    let existing_entry = queue.iter().rev()
                        .find(|entry| entry.track_id == track.id)
                        .cloned();
                    match existing_entry {
                        Some(entry) => {
                            if let Some(position) = queue.iter().position(|row| {
                                row.queue_entry_id == entry.queue_entry_id
                            }) {
                                ui.set_selected_queue_index(position as i32);
                            }
                            entry
                        }
                        None => {
                            let entry = QueueEntry {
                                queue_entry_id: Uuid::new_v4(),
                                track_id: track.id,
                                position: queue.len() as i32,
                            };
                            queue.push(entry.clone());
                            if db_lock.save_queue(&queue).is_ok() {
                                ui.set_selected_queue_index((queue.len() - 1) as i32);
                            }
                            entry
                        }
                    }
                };
                let engine_track = unified_track_to_legacy_track(track.clone());
                (engine_track.source, track.id, entry.queue_entry_id, track)
            } else if !queue_entries.is_empty() {
                let qidx = ui.get_selected_queue_index();
                let target_qidx = if qidx >= 0 && (qidx as usize) < queue_entries.len() { qidx as usize } else { 0 };
                let entry = &queue_entries[target_qidx];
                let track = all_tracks.iter().find(|t| t.id == entry.track_id).cloned();
                match track {
                    Some(t) => {
                        let engine_track = unified_track_to_legacy_track(t.clone());
                        (engine_track.source, t.id, entry.queue_entry_id, t)
                    },
                    None => return,
                }
            } else {
                ui.set_player_state_label("Choose a track to play".into());
                return;
            }
        };

        let session_token = Uuid::new_v4();
        play_track_now(
            &ui,
            &player_for_play,
            &db_for_play,
            target_track,
            target_queue_entry_id,
            session_token,
            &session_token_for_play,
            &active_entry_for_play,
        );
    });

    let db_for_home = Arc::clone(&db);
    let player_for_home = Arc::clone(&player);
    let session_for_home = Arc::clone(&active_session_token);
    let entry_for_home = Arc::clone(&active_playing_queue_entry_id);
    let ui_handle_home = ui.as_weak();
    ui.on_recent_track_selected(move |index| {
        if let Some(ui) = ui_handle_home.upgrade() {
            if let Some(track) = home_recent_tracks(&db_for_home).get(index as usize).cloned() {
                play_from_home(&ui, &player_for_home, &db_for_home, track,
                               &session_for_home, &entry_for_home);
            }
        }
    });

    let db_for_recent_album = Arc::clone(&db);
    let player_for_recent_album = Arc::clone(&player);
    let session_for_recent_album = Arc::clone(&active_session_token);
    let entry_for_recent_album = Arc::clone(&active_playing_queue_entry_id);
    let ui_handle_recent_album = ui.as_weak();
    ui.on_recent_album_selected(move |index| {
        let Some(ui) = ui_handle_recent_album.upgrade() else { return };
        let albums = home_recent_albums(&db_for_recent_album);
        let Some(album) = albums.get(index as usize).cloned() else { return };
        let tracks = {
            let db_lock = db_for_recent_album.lock().unwrap();
            db_lock.get_all_unified_tracks().unwrap_or_default()
                .into_iter()
                .filter(|track| {
                    track.album.as_deref()
                        .map(|name| name.trim().eq_ignore_ascii_case(&album.title))
                        .unwrap_or(false)
                        && (album.artist.is_empty()
                            || track.artists.iter().any(|name| {
                                name.eq_ignore_ascii_case(&album.artist)
                            }))
                })
                .collect::<Vec<_>>()
        };
        if tracks.is_empty() {
            ui.set_player_state_label("That album has no playable tracks".into());
            return;
        }
        play_queue_from_tracks(
            &ui,
            &player_for_recent_album,
            &db_for_recent_album,
            tracks,
            &session_for_recent_album,
            &entry_for_recent_album,
        );
    });

    let db_for_library_track = Arc::clone(&db);
    let player_for_library_track = Arc::clone(&player);
    let session_for_library_track = Arc::clone(&active_session_token);
    let entry_for_library_track = Arc::clone(&active_playing_queue_entry_id);
    let ui_handle_library_track = ui.as_weak();
    ui.on_library_track_selected(move |index| {
        let Some(ui) = ui_handle_library_track.upgrade() else { return };
        // Resolve by the row's stable id, not by list position: saving another
        // track can rebuild the library between the click and this handler.
        let Some(row) = ui.get_library_track_list().row_data(index.max(0) as usize) else {
            return;
        };
        let Ok(track_id) = Uuid::parse_str(row.id.as_str()) else { return };
        let track = db_for_library_track.lock().ok()
            .and_then(|db_lock| db_lock.get_unified_track(track_id).ok().flatten());
        let Some(track) = track else {
            ui.set_player_state_label("That saved track is no longer available".into());
            return;
        };
        play_from_home(
            &ui,
            &player_for_library_track,
            &db_for_library_track,
            track,
            &session_for_library_track,
            &entry_for_library_track,
        );
    });

    let db_for_cover = Arc::clone(&db);
    let ui_handle_cover = ui.as_weak();
    ui.on_playlist_cover_clicked(move || {
        let Some(ui) = ui_handle_cover.upgrade() else { return };
        let playlist_index = ui.get_selected_playlist_index();
        if playlist_index < 0 {
            ui.set_player_state_label("Open a playlist first".into());
            return;
        }
        let playlist = {
            let db_lock = db_for_cover.lock().unwrap();
            db_lock.get_playlists().unwrap_or_default()
                .get(playlist_index as usize).cloned()
        };
        let Some(playlist) = playlist else { return };
        let Some(source) = rfd::FileDialog::new()
            .add_filter("Images", &["png", "jpg", "jpeg", "webp", "gif"])
            .set_title("Choose a playlist cover")
            .pick_file()
        else { return };
        match import_playlist_cover(&source, playlist.id) {
            Ok(path) => {
                let saved = db_for_cover.lock().unwrap()
                    .set_playlist_artwork(playlist.id, Some(&path.to_string_lossy()));
                match saved {
                    Ok(()) => {
                        refresh_playlist_list(&ui, &db_for_cover);
                        refresh_playlist_detail(&ui, &db_for_cover);
                        refresh_home_sections_inner(&ui, &db_for_cover, false);
                        ui.set_player_state_label(format!("Cover updated for {}", playlist.name).into());
                    }
                    Err(error) => ui.set_player_state_label(
                        format!("Could not save the playlist cover: {error}").into()),
                }
            }
            Err(error) => ui.set_player_state_label(error.into()),
        }
    });

    let db_for_cover_reset = Arc::clone(&db);
    let ui_handle_cover_reset = ui.as_weak();
    ui.on_playlist_cover_reset_clicked(move || {
        let Some(ui) = ui_handle_cover_reset.upgrade() else { return };
        let playlist_index = ui.get_selected_playlist_index();
        if playlist_index < 0 {
            return;
        }
        let playlist = {
            let db_lock = db_for_cover_reset.lock().unwrap();
            db_lock.get_playlists().unwrap_or_default()
                .get(playlist_index as usize).cloned()
        };
        let Some(playlist) = playlist else { return };
        if let Some(previous) = playlist.artwork_path.as_deref() {
            remove_generated_playlist_cover(Path::new(previous));
        }
        match db_for_cover_reset.lock().unwrap()
            .set_playlist_artwork(playlist.id, None)
        {
            Ok(()) => {
                refresh_playlist_list(&ui, &db_for_cover_reset);
                refresh_playlist_detail(&ui, &db_for_cover_reset);
                refresh_home_sections_inner(&ui, &db_for_cover_reset, false);
                ui.set_player_state_label(
                    format!("{} uses its generated cover again", playlist.name).into());
            }
            Err(error) => ui.set_player_state_label(
                format!("Could not reset the playlist cover: {error}").into()),
        }
    });

    let db_for_recommended = Arc::clone(&db);
    let player_for_recommended = Arc::clone(&player);
    let session_for_recommended = Arc::clone(&active_session_token);
    let entry_for_recommended = Arc::clone(&active_playing_queue_entry_id);
    let ui_handle_recommended = ui.as_weak();
    ui.on_recommended_track_selected(move |index| {
        if let Some(ui) = ui_handle_recommended.upgrade() {
            if let Some(track) = home_recommended_tracks(&db_for_recommended).get(index as usize).cloned() {
                play_from_home(&ui, &player_for_recommended, &db_for_recommended, track,
                               &session_for_recommended, &entry_for_recommended);
            }
        }
    });

    let player_for_skip_back = Arc::clone(&player);
    let session_for_skip_back = Arc::clone(&active_session_token);
    let seek_time_for_skip_back = Arc::clone(&last_seek_at);
    ui.on_skip_backward_clicked(move || {
        if let Some(token) = *session_for_skip_back.lock().unwrap() {
            // Backend-owned relative skip (default 15s, configurable at runtime
            // via set_skip_interval). Skips accumulate, so this runs forever.
            *seek_time_for_skip_back.lock().unwrap() = Some(Instant::now());
            player_for_skip_back.skip_back(token);
        }
    });

    let player_for_skip_forward = Arc::clone(&player);
    let session_for_skip_forward = Arc::clone(&active_session_token);
    let seek_time_for_skip_forward = Arc::clone(&last_seek_at);
    ui.on_skip_forward_clicked(move || {
        if let Some(token) = *session_for_skip_forward.lock().unwrap() {
            *seek_time_for_skip_forward.lock().unwrap() = Some(Instant::now());
            player_for_skip_forward.skip(token);
        }
    });

    let player_for_seek = Arc::clone(&player);
    let session_for_seek = Arc::clone(&active_session_token);
    let last_seek_at_for_handler = Arc::clone(&last_seek_at);
    ui.on_seek_clicked(move |position| {
        *last_seek_at_for_handler.lock().unwrap() = Some(Instant::now());
        if let Some(token) = *session_for_seek.lock().unwrap() {
            player_for_seek.seek(position as f64, token);
        }
    });

    let player_for_stop = Arc::clone(&player);
    let ui_handle_stop = ui.as_weak();
    let manual_stopped_for_stop = Arc::clone(&manual_stopped);
    let session_token_for_stop = Arc::clone(&active_session_token);
    let active_entry_for_stop = Arc::clone(&active_playing_queue_entry_id);
    let failed_for_stop = Arc::clone(&failed_queue_entries);
    ui.on_stop_clicked(move || {
        bump_playback_intent();
        manual_stopped_for_stop.store(true, Ordering::Release);
        if let Ok(mut failed) = failed_for_stop.lock() {
            failed.clear();
        }
        let token = session_token_for_stop.lock().unwrap().take();
        *active_entry_for_stop.lock().unwrap() = None;
        if let Some(t) = token {
            player_for_stop.stop(t);
        }
        if let Some(ui) = ui_handle_stop.upgrade() {
            ui.set_player_state_label("Idle".into());
            ui.set_playing_queue_index(-1);
        }
    });

    let player_for_poll = Arc::clone(&player);
    let db_for_poll = Arc::clone(&db);
    let ui_handle_poll = ui.as_weak();
    let manual_stopped_for_poll = Arc::clone(&manual_stopped);
    let session_token_for_poll = Arc::clone(&active_session_token);
    let active_entry_for_poll = Arc::clone(&active_playing_queue_entry_id);
    let last_seek_at_for_poll = Arc::clone(&last_seek_at);
    let player_for_adv = Arc::clone(&player);
    let discord_for_poll = Arc::clone(&discord_connection);
    let autoplay_for_poll = Arc::clone(&autoplay_setting);
    let radio_cache_for_poll = Arc::clone(&radio_cache);
    let failed_for_poll = Arc::clone(&failed_queue_entries);

    std::thread::spawn(move || {
        let mut last_persisted_position = u64::MAX;
        let mut current_presence_title = String::new();
        let mut current_presence_artist = String::new();
        // A session may legitimately spend a minute resolving a remote stream,
        // but it must never stay "Loading" forever. This records when the
        // current session entered Loading so the watchdog below can end it
        // with an explanation instead of an endless spinner.
        let mut loading_since: Option<(Uuid, Instant)> = None;
        loop {
            std::thread::sleep(std::time::Duration::from_millis(100));
            if ui_handle_poll.upgrade().is_none() {
                break;
            }

            let events = player_for_poll.poll_events();
            for ev in events {
                match ev {
                    PlayerEvent::SessionStarted { session_token, track_id, queue_entry_id } => {
                        let active_token = *session_token_for_poll.lock().unwrap();
                        if Some(session_token) != active_token {
                            continue;
                        }
                        loading_since = None;
                        // Every successfully started session clears a prior manual stop,
                        // including tracks launched from home shelves and song menus.
                        manual_stopped_for_poll.store(false, Ordering::Release);
                        *active_entry_for_poll.lock().unwrap() = Some(queue_entry_id);
                        if let Ok(mut failed) = failed_for_poll.lock() {
                            failed.clear();
                        }

                        let (title, artist, qpos, cover_track, has_cover, next_source) = {
                            let db_l = db_for_poll.lock().unwrap();
                            let tracks = db_l.get_all_unified_tracks().unwrap_or_default();
                            let queue_entries = db_l.get_queue().unwrap_or_default();
                            let track = tracks.iter().find(|t| t.id == track_id);

                            let t_title = track.map(|t| t.title.clone()).unwrap_or_default();
                            let t_artist = track.map(|t| t.artists.join(", ")).unwrap_or_default();
                            let has_cover = track.map(|t| unified_track_artwork_url(t).is_some() || matches!(
                                t.target,
                                PlaybackTarget::Native(PlaybackSource::LocalFile { .. })
                            )).unwrap_or(false);
                            let cover_track = track.cloned();
                            let _ = db_l.set_state_value("current_track_id", &track_id.to_string());
                            // Record a song only after the player confirms the
                            // session started; failed attempts are not listening history.
                            remember_recent_track(&db_l, track_id);

                            let qpos = queue_entries.iter()
                                .position(|e| e.queue_entry_id == queue_entry_id)
                                .map(|p| p as i32)
                                .unwrap_or(-1);
                            // Warm the next queue row while this track plays.
                            // Podcasts are excluded: episodes are usually much
                            // larger than songs and should not be fetched ahead.
                            let next_source = (qpos >= 0)
                                .then(|| queue_entries.get(qpos as usize + 1))
                                .flatten()
                                .and_then(|entry| tracks.iter().find(|t| t.id == entry.track_id))
                                .filter(|track| {
                                    !is_podcast_track(track)
                                        && !is_removed_catalogue(&track.source)
                                })
                                .and_then(|track| match &track.target {
                                    PlaybackTarget::Native(source) => Some(source.clone()),
                                    _ => None,
                                });

                            (t_title, t_artist, qpos, cover_track, has_cover, next_source)
                        };
                        let is_last_queued_track = next_source.is_none();
                        if let Some(source) = next_source {
                            player_for_poll.prefetch(source);
                        }
                        if is_last_queued_track {
                            if let Some(seed) = cover_track.clone().filter(|track| {
                                !is_podcast_track(track) && !is_removed_catalogue(&track.source)
                            }) {
                                let already_cached = radio_cache_for_poll.lock().unwrap()
                                    .as_ref()
                                    .map(|(seed_id, _)| *seed_id == seed.id)
                                    .unwrap_or(false);
                                if !already_cached {
                                    // Fetch radio while the last song is still
                                    // playing, so the next transition does not
                                    // start with a network search.
                                    let cache = Arc::clone(&radio_cache_for_poll);
                                    let db = Arc::clone(&db_for_poll);
                                    let player = Arc::clone(&player_for_poll);
                                    std::thread::spawn(move || {
                                        let tracks = radio_tracks_for_seed(&seed, &db);
                                        if let Some(first) = tracks.first() {
                                            if let PlaybackTarget::Native(source) = &first.target {
                                                player.prefetch(source.clone());
                                            }
                                        }
                                        *cache.lock().unwrap() = Some((seed.id, tracks));
                                    });
                                }
                            }
                        }
                        current_presence_title = title.clone();
                        current_presence_artist = artist.clone();
                        update_discord_from_database(
                            &db_for_poll, &discord_for_poll, &ui_handle_poll,
                            &current_presence_title, &current_presence_artist, "Playing",
                        );

                        let ui_weak = ui_handle_poll.clone();
                        let db_for_recent_refresh = Arc::clone(&db_for_poll);
                        let _ = slint::invoke_from_event_loop(move || {
                            if let Some(ui) = ui_weak.upgrade() {
                                ui.set_current_track_title(title.into());
                                ui.set_current_track_artist(artist.into());
                                ui.set_current_track_cover(
                                    cover_track.as_ref().map(unified_track_cover).unwrap_or_default()
                                );
                                ui.set_has_current_cover(has_cover);
                                ui.set_playing_queue_index(qpos);
                                ui.set_selected_queue_index(qpos);
                                ui.set_player_state_label("Playing".into());
                                refresh_home_sections(&ui, &db_for_recent_refresh);
                            }
                        });
                    }
                    PlayerEvent::Paused { session_token } => {
                        if Some(session_token) != *session_token_for_poll.lock().unwrap() { continue; }
                        update_discord_from_database(&db_for_poll, &discord_for_poll, &ui_handle_poll, &current_presence_title, &current_presence_artist, "Paused");
                        let ui_weak = ui_handle_poll.clone();
                        let _ = slint::invoke_from_event_loop(move || {
                            if let Some(ui) = ui_weak.upgrade() {
                                ui.set_player_state_label("Paused".into());
                            }
                        });
                    }
                    PlayerEvent::Resumed { session_token } => {
                        if Some(session_token) != *session_token_for_poll.lock().unwrap() { continue; }
                        update_discord_from_database(&db_for_poll, &discord_for_poll, &ui_handle_poll, &current_presence_title, &current_presence_artist, "Playing");
                        let ui_weak = ui_handle_poll.clone();
                        let _ = slint::invoke_from_event_loop(move || {
                            if let Some(ui) = ui_weak.upgrade() {
                                ui.set_player_state_label("Playing".into());
                            }
                        });
                    }
                    PlayerEvent::Stopped { session_token } | PlayerEvent::SessionTerminated { session_token } => {
                        clear_discord_presence(&mut discord_for_poll.lock().unwrap());
                        let was_active = {
                            let mut active_token_lock = session_token_for_poll.lock().unwrap();
                            if Some(session_token) == *active_token_lock {
                                *active_token_lock = None;
                                *active_entry_for_poll.lock().unwrap() = None;
                                true
                            } else {
                                false
                            }
                        };
                        // A session that ends on its own must not leave the
                        // transport stuck on "Playing". A replacement play
                        // has already installed a newer token, so that case
                        // never matches here and cannot flicker the label.
                        if was_active {
                            let ui_weak = ui_handle_poll.clone();
                            let _ = slint::invoke_from_event_loop(move || {
                                if let Some(ui) = ui_weak.upgrade() {
                                    ui.set_player_state_label("Idle".into());
                                    ui.set_playing_queue_index(-1);
                                }
                            });
                        }
                    }
                    PlayerEvent::PlaybackFailed { session_token, error_message } => {
                        if Some(session_token) != *session_token_for_poll.lock().unwrap() { continue; }
                        // A failed session must always leave a diagnostic in
                        // the journal; the label only shows a short version.
                        eprintln!(
                            "Raptor Music: playback failed for session {session_token}: {error_message}"
                        );
                        // Clear the failed session now. Leaving its token in
                        // place made the next Play press try to pause or
                        // resume a session that no longer existed.
                        *session_token_for_poll.lock().unwrap() = None;
                        let failed_entry = active_entry_for_poll.lock().unwrap().take();
                        loading_since = None;
                        clear_discord_presence(&mut discord_for_poll.lock().unwrap());
                        // Remember the failed row and, during autoplay, move
                        // on to the next playable row so one bad track cannot
                        // freeze the queue. Failed rows are skipped until a
                        // track actually starts or the listener clears them.
                        let autoplay = autoplay_for_poll.load(Ordering::Acquire);
                        let manual = manual_stopped_for_poll.load(Ordering::Acquire);
                        let failed_snapshot = if let Ok(mut failed) = failed_for_poll.lock() {
                            if let Some(failed_entry_id) = failed_entry {
                                failed.insert(failed_entry_id);
                            }
                            failed.clone()
                        } else {
                            HashSet::new()
                        };
                        let mut auto_advanced = false;
                        if autoplay && !manual {
                            if let Some(failed_entry_id) = failed_entry {
                                let (q_entries, a_tracks) = {
                                    let db_l = db_for_poll.lock().unwrap();
                                    (
                                        db_l.get_queue().unwrap_or_default(),
                                        db_l.get_all_unified_tracks().unwrap_or_default(),
                                    )
                                };
                                let current_index = q_entries.iter()
                                    .position(|entry| entry.queue_entry_id == failed_entry_id);
                                if let Some(current_index) = current_index {
                                    let mut manager = queue_manager_for(&q_entries, Some(current_index), &failed_snapshot);
                                    if let QueueAction::Play(next_index) = manager.on_failed(current_index) {
                                        if let Some(next_entry) = q_entries.get(next_index).cloned() {
                                            if let Some(unified) = a_tracks.iter()
                                                .find(|track| track.id == next_entry.track_id)
                                                .cloned()
                                            {
                                                auto_advanced = true;
                                                let intent = current_playback_intent();
                                                let ui_weak = ui_handle_poll.clone();
                                                let player = Arc::clone(&player_for_poll);
                                                let db = Arc::clone(&db_for_poll);
                                                let session = Arc::clone(&session_token_for_poll);
                                                let active_entry = Arc::clone(&active_entry_for_poll);
                                                let _ = slint::invoke_from_event_loop(move || {
                                                    if let Some(ui) = ui_weak.upgrade() {
                                                        if current_playback_intent() != intent {
                                                            return;
                                                        }
                                                        play_track_now(
                                                            &ui,
                                                            &player,
                                                            &db,
                                                            unified,
                                                            next_entry.queue_entry_id,
                                                            Uuid::new_v4(),
                                                            &session,
                                                            &active_entry,
                                                        );
                                                    }
                                                });
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        if !auto_advanced {
                            let message = format!("Playback failed: {}", short_error(&error_message));
                            let ui_weak = ui_handle_poll.clone();
                            let _ = slint::invoke_from_event_loop(move || {
                                if let Some(ui) = ui_weak.upgrade() {
                                    ui.set_player_state_label(message.into());
                                    ui.set_playing_queue_index(-1);
                                    ui.set_selected_queue_index(-1);
                                }
                            });
                        }
                    }
                    PlayerEvent::NaturalEof { session_token, queue_entry_id } => {
                        if Some(session_token) != *session_token_for_poll.lock().unwrap() { continue; }
                        let manual = manual_stopped_for_poll.load(Ordering::Acquire);
                        let autoplay = autoplay_for_poll.load(Ordering::Acquire);
                        let intent = current_playback_intent();
                        let mut next_started = false;
                        if !manual && autoplay {
                            let db_l2 = db_for_poll.lock().unwrap();
                            let q_entries = db_l2.get_queue().unwrap_or_default();
                            let a_tracks = db_l2.get_all_unified_tracks().unwrap_or_default();
                            drop(db_l2);

                            let current_index = q_entries.iter()
                                .position(|e| e.queue_entry_id == queue_entry_id);
                            let current_unified = current_index
                                .and_then(|index| q_entries.get(index))
                                .and_then(|entry| a_tracks.iter().find(|track| track.id == entry.track_id))
                                .cloned();
                            let is_podcast = current_unified.as_ref()
                                .map(is_podcast_track)
                                .unwrap_or(false);
                            let failed = failed_for_poll.lock().map(|set| set.clone()).unwrap_or_default();
                            let mut manager = queue_manager_for(&q_entries, current_index, &failed);
                            match manager.on_natural_end(is_podcast) {
                                QueueAction::Play(next_index) => {
                                    if let Some(next_entry) = q_entries.get(next_index).cloned() {
                                        if let Some(unified) = a_tracks.iter()
                                            .find(|track| track.id == next_entry.track_id)
                                            .cloned()
                                        {
                                            // Use the same routing as one-tap playback so queue
                                            // advancement preserves provider resolution, history,
                                            // artwork, and error feedback.
                                            let ui_weak = ui_handle_poll.clone();
                                            let player = Arc::clone(&player_for_adv);
                                            let db = Arc::clone(&db_for_poll);
                                            let session = Arc::clone(&session_token_for_poll);
                                            let active_entry = Arc::clone(&active_entry_for_poll);
                                            next_started = true;
                                            let _ = slint::invoke_from_event_loop(move || {
                                                if let Some(ui) = ui_weak.upgrade() {
                                                    if current_playback_intent() != intent {
                                                        return;
                                                    }
                                                    play_track_now(
                                                        &ui,
                                                        &player,
                                                        &db,
                                                        unified,
                                                        next_entry.queue_entry_id,
                                                        Uuid::new_v4(),
                                                        &session,
                                                        &active_entry,
                                                    );
                                                }
                                            });
                                        }
                                    }
                                }
                                QueueAction::Radio => {
                                    if let Some(seed) = current_unified.filter(|track| {
                                        !is_podcast_track(track) && !is_removed_catalogue(&track.source)
                                    }) {
                                        // End of a music queue: fetch a radio refill in the
                                        // background and keep playing. The session token is
                                        // re-checked after the fetch so a Stop or a different
                                        // song cannot be interrupted by a stale radio result.
                                        next_started = true;
                                        let ui_weak_loading = ui_handle_poll.clone();
                                        let _ = slint::invoke_from_event_loop(move || {
                                            if let Some(ui) = ui_weak_loading.upgrade() {
                                                ui.set_player_state_label("Loading".into());
                                                ui.set_playing_queue_index(-1);
                                            }
                                        });
                                        let ui_weak = ui_handle_poll.clone();
                                        let player = Arc::clone(&player_for_adv);
                                        let db = Arc::clone(&db_for_poll);
                                        let session = Arc::clone(&session_token_for_poll);
                                        let active_entry = Arc::clone(&active_entry_for_poll);
                                        let seed_id = seed.id;
                                        let cached_radio = radio_cache_for_poll.lock().unwrap().take()
                                            .filter(|(cached_seed, _)| *cached_seed == seed_id)
                                            .map(|(_, tracks)| tracks);
                                        let autoplay_for_radio = Arc::clone(&autoplay_for_poll);
                                        std::thread::spawn(move || {
                                            let additions = cached_radio
                                                .unwrap_or_else(|| radio_tracks_for_seed(&seed, &db));
                                            let _ = slint::invoke_from_event_loop(move || {
                                                if let Some(ui) = ui_weak.upgrade() {
                                                    if current_playback_intent() != intent
                                                        || !autoplay_for_radio.load(Ordering::Acquire)
                                                    {
                                                        return;
                                                    }
                                                    let (first_track, first_entry) = {
                                                        let db_lock = db.lock().unwrap();
                                                        let mut queue = db_lock.get_queue().unwrap_or_default();
                                                        let mut first_track = None;
                                                        let mut first_entry = None;
                                                        let positions = radio_append_positions(
                                                            queue.iter().map(|entry| entry.position).max(),
                                                            additions.len(),
                                                        );
                                                        for (track, position) in additions.into_iter().zip(positions) {
                                                            if db_lock.upsert_unified_track(&track).is_err() {
                                                                continue;
                                                            }
                                                            let position = position as i32;
                                                            let entry = QueueEntry {
                                                                queue_entry_id: Uuid::new_v4(),
                                                                track_id: track.id,
                                                                position,
                                                            };
                                                            queue.push(entry.clone());
                                                            if first_entry.is_none() {
                                                                first_entry = Some(entry);
                                                                first_track = Some(track);
                                                            }
                                                        }
                                                        if first_entry.is_some() {
                                                            let _ = db_lock.save_queue(&queue);
                                                        }
                                                        (first_track, first_entry)
                                                    };
                                                    if let (Some(track), Some(entry)) = (first_track, first_entry) {
                                                        refresh_queue_list(&ui, &db);
                                                        play_track_now(
                                                            &ui,
                                                            &player,
                                                            &db,
                                                            track,
                                                            entry.queue_entry_id,
                                                            Uuid::new_v4(),
                                                            &session,
                                                            &active_entry,
                                                        );
                                                    } else {
                                                        ui.set_player_state_label(
                                                            "Queue finished · radio found no more tracks".into(),
                                                        );
                                                        ui.set_playing_queue_index(-1);
                                                    }
                                                }
                                            });
                                        });
                                    }
                                }
                                QueueAction::Finished => {}
                            }
                        }
                        if !manual && !next_started {
                            let label = if autoplay { "Queue finished" } else { "Track finished" };
                            let ui_weak = ui_handle_poll.clone();
                            let _ = slint::invoke_from_event_loop(move || {
                                if let Some(ui) = ui_weak.upgrade() {
                                    ui.set_player_state_label(label.into());
                                    ui.set_playing_queue_index(-1);
                                }
                            });
                        }
                        // The engine emits SessionTerminated for this token
                        // immediately after NaturalEof. The session has ended
                        // here, so clear it now; otherwise that termination
                        // event would queue a late "Idle" label update after
                        // the next-track or finished update above and hide the
                        // real state while the next track loads.
                        *session_token_for_poll.lock().unwrap() = None;
                        *active_entry_for_poll.lock().unwrap() = None;
                    }
                }
            }

            // Watchdog: every claimed session must resolve into playback or a
            // message. It tracks the session token rather than trusting the
            // engine to have recorded Loading, so a wedged audio worker cannot
            // leave "Loading" on screen indefinitely. Once sound is flowing
            // (or the user paused it) the load deadline no longer applies.
            let active_token = *session_token_for_poll.lock().unwrap();
            match active_token {
                Some(_)
                    if matches!(
                        player_for_poll.get_state(),
                        PlayerState::Playing | PlayerState::Paused
                    ) =>
                {
                    loading_since = None;
                }
                Some(token) => {
                    let started = match loading_since {
                        Some((tracked, at)) if tracked == token => at,
                        _ => {
                            loading_since = Some((token, Instant::now()));
                            Instant::now()
                        }
                    };
                    if let Some(reason) =
                        stalled_session_reason(player_for_poll.get_state(), started.elapsed())
                    {
                        eprintln!("Raptor Music: session {token} never started: {reason}");
                        player_for_poll.stop(token);
                        *session_token_for_poll.lock().unwrap() = None;
                        *active_entry_for_poll.lock().unwrap() = None;
                        loading_since = None;
                        clear_discord_presence(&mut discord_for_poll.lock().unwrap());
                        let ui_weak = ui_handle_poll.clone();
                        let _ = slint::invoke_from_event_loop(move || {
                            if let Some(ui) = ui_weak.upgrade() {
                                ui.set_player_state_label(reason.into());
                                ui.set_playing_queue_index(-1);
                            }
                        });
                    }
                }
                None => loading_since = None,
            }

            let pos = player_for_poll.get_position_secs();
            let duration = player_for_poll.get_duration_secs().unwrap_or(0);
            let seeking = last_seek_at_for_poll.lock().unwrap()
                .as_ref()
                .map(|last| last.elapsed() < Duration::from_millis(500))
                .unwrap_or(false);
            if !seeking && pos != last_persisted_position {
                if let Ok(db_l) = db_for_poll.lock() {
                    let _ = db_l.set_state_value("position_secs", &pos.to_string());
                }
                last_persisted_position = pos;
            }
            let ui_weak_tick = ui_handle_poll.clone();
            let _ = slint::invoke_from_event_loop(move || {
                if let Some(ui) = ui_weak_tick.upgrade() {
                    ui.set_duration_secs(duration as f32);
                    // The slider owns the preview value while the user is dragging.
                    // Keep it until Seek is pressed; the backend's short seek window
                    // then protects the requested position while the decoder restarts.
                    let slider_editing = ui.get_is_seeking();
                    let display_pos = if seeking || slider_editing {
                        ui.get_playback_position_secs().max(0.0) as u64
                    } else {
                        ui.set_playback_position_secs(pos as f32);
                        pos
                    };
                    ui.set_progress_label(format!(
                        "{}:{:02} / {}:{:02}",
                        display_pos / 60, display_pos % 60, duration / 60, duration % 60
                    ).into());
                }
            });
        }
    });

    ui.run()?;
    Ok(())
}

fn render_presence_template(template: &str, title: &str, artist: &str, playback_state: &str) -> String {
    template
        .replace("{title}", title)
        .replace("{artist}", artist)
        .replace("{status}", playback_state)
}

#[cfg(unix)]
struct DiscordConnection {
    client_id: String,
    stream: UnixStream,
}

#[cfg(not(unix))]
struct DiscordConnection;

#[cfg(unix)]
fn write_discord_frame(stream: &mut UnixStream, opcode: u32, payload: &serde_json::Value) -> Result<(), String> {
    let bytes = serde_json::to_vec(payload).map_err(|error| error.to_string())?;
    let length = u32::try_from(bytes.len()).map_err(|_| "Discord RPC payload is too large".to_string())?;
    stream.write_all(&opcode.to_le_bytes()).map_err(|error| error.to_string())?;
    stream.write_all(&length.to_le_bytes()).map_err(|error| error.to_string())?;
    stream.write_all(&bytes).map_err(|error| error.to_string())
}

#[cfg(unix)]
fn read_discord_frame(stream: &mut UnixStream) -> Result<(u32, serde_json::Value), String> {
    let mut header = [0u8; 8];
    stream.read_exact(&mut header)
        .map_err(|error| format!("Discord RPC response was not received: {error}"))?;
    let opcode = u32::from_le_bytes([header[0], header[1], header[2], header[3]]);
    let length = u32::from_le_bytes([header[4], header[5], header[6], header[7]]) as usize;
    if length == 0 || length > 64 * 1024 {
        return Err("Discord RPC response had an invalid payload size".into());
    }
    let mut bytes = vec![0u8; length];
    stream.read_exact(&mut bytes)
        .map_err(|error| format!("Discord RPC response was incomplete: {error}"))?;
    let payload = serde_json::from_slice(&bytes)
        .map_err(|_| "Discord RPC returned invalid JSON".to_string())?;
    Ok((opcode, payload))
}

#[cfg(unix)]
fn read_discord_response(stream: &mut UnixStream) -> Result<(u32, serde_json::Value), String> {
    loop {
        let (opcode, payload) = read_discord_frame(stream)?;
        // Discord RPC clients may ping at any point, including during the
        // handshake or while an activity update is awaiting acknowledgement.
        if opcode == 3 {
            write_discord_frame(stream, 4, &payload)
                .map_err(|error| format!("Could not answer Discord RPC ping: {error}"))?;
            continue;
        }
        return Ok((opcode, payload));
    }
}

#[cfg(unix)]
fn append_discord_socket_candidates(candidates: &mut Vec<PathBuf>, root: &Path) {
    // Native installs expose the socket directly in the runtime directory.
    // Flatpak clients commonly place it inside their application runtime dir.
    const CLIENT_IDS: &[&str] = &[
        "com.discordapp.Discord",
        "com.discordapp.DiscordCanary",
        "com.discordapp.DiscordPTB",
        "dev.vencord.Vesktop",
        "io.github.equicord.equibop",
    ];
    for index in 0..10 {
        let socket = format!("discord-ipc-{index}");
        let direct = root.join(&socket);
        if !candidates.contains(&direct) { candidates.push(direct); }
        for client_id in CLIENT_IDS {
            let nested = root.join("app").join(client_id).join(&socket);
            if !candidates.contains(&nested) { candidates.push(nested); }
        }
    }

    // Home other Flatpak-packaged Discord-compatible clients without
    // hard-coding their application IDs (Vesktop forks, Equibop, ArmCord, etc.).
    let app_root = root.join("app");
    if let Ok(apps) = std::fs::read_dir(app_root) {
        for app in apps.flatten() {
            for index in 0..10 {
                let socket = app.path().join(format!("discord-ipc-{index}"));
                if !candidates.contains(&socket) {
                    candidates.push(socket);
                }
            }
        }
    }
}

#[cfg(unix)]
fn connect_discord_rpc(client_id: &str) -> Result<DiscordConnection, String> {
    let mut candidates = Vec::new();
    if let Some(explicit) = std::env::var_os("DISCORD_IPC_PATH") {
        candidates.push(PathBuf::from(explicit));
    }
    if let Some(runtime) = std::env::var_os("XDG_RUNTIME_DIR") {
        append_discord_socket_candidates(&mut candidates, &PathBuf::from(runtime));
    }
    if let Some(uid) = std::env::var_os("UID") {
        let root = PathBuf::from("/run/user").join(uid);
        append_discord_socket_candidates(&mut candidates, &root);
    }
    for index in 0..10 {
        let socket = PathBuf::from(format!("/tmp/discord-ipc-{index}"));
        if !candidates.contains(&socket) { candidates.push(socket); }
    }

    let mut last_error = None;
    for path in candidates {
        if !path.exists() { continue; }
        match UnixStream::connect(&path) {
            Ok(mut stream) => {
                stream.set_read_timeout(Some(Duration::from_secs(2))).ok();
                stream.set_write_timeout(Some(Duration::from_secs(2))).ok();
                let handshake = serde_json::json!({"v": 1, "client_id": client_id});
                if let Err(error) = write_discord_frame(&mut stream, 0, &handshake) {
                    last_error = Some(format!("Could not start Discord RPC handshake at {}: {error}", path.display()));
                    continue;
                }
                match read_discord_response(&mut stream) {
                    Ok((2, response)) if response.get("evt").and_then(serde_json::Value::as_str) == Some("READY") => {
                        return Ok(DiscordConnection { client_id: client_id.to_string(), stream });
                    }
                    Ok((_, response)) => {
                        last_error = Some(format!(
                            "Discord-compatible client at {} did not send READY: {}",
                            path.display(),
                            response.get("evt").and_then(serde_json::Value::as_str).unwrap_or("unknown response")
                        ));
                    }
                    Err(error) => last_error = Some(format!("Discord RPC handshake at {} failed: {error}", path.display())),
                }
            }
            Err(error) => last_error = Some(error.to_string()),
        }
    }
    Err(last_error.unwrap_or_else(|| "No compatible Discord IPC socket was found. Open Discord, Vesktop or Equibop first.".into()))
}

#[cfg(unix)]
fn send_discord_presence(
    connection: &mut Option<DiscordConnection>,
    client_id: &str,
    details_template: &str,
    state_template: &str,
    custom_phrase: &str,
    title: &str,
    artist: &str,
    playback_state: &str,
) -> Result<(), String> {
    if client_id.trim().is_empty() {
        return Err("Discord Application Client ID is missing".into());
    }
    if connection.as_ref().map_or(true, |current| current.client_id != client_id) {
        *connection = Some(connect_discord_rpc(client_id)?);
    }
    let track_details = render_presence_template(details_template, title, artist, playback_state);
    let phrase = render_presence_template(custom_phrase, title, artist, playback_state);
    let details = if phrase.trim().is_empty() {
        track_details
    } else if track_details.trim().is_empty() {
        phrase
    } else {
        format!("{phrase} {track_details}")
    };
    let mut state = render_presence_template(state_template, title, artist, playback_state);
    if playback_state == "Paused" && !state_template.contains("{status}") {
        state = if state.trim().is_empty() { "Paused".into() } else { format!("{state} · Paused") };
    }
    let activity = serde_json::json!({
        "details": details.chars().take(128).collect::<String>(),
        "state": state.chars().take(128).collect::<String>(),
        "instance": false
    });
    let nonce = Uuid::new_v4().to_string();
    let payload = serde_json::json!({
        "cmd": "SET_ACTIVITY",
        "args": { "pid": std::process::id(), "activity": activity },
        "nonce": nonce
    });
    let current = connection.as_mut().expect("Discord connection was initialized");
    let result = write_discord_frame(&mut current.stream, 1, &payload)
        .and_then(|()| read_discord_response(&mut current.stream))
        .and_then(|(opcode, response)| {
            if opcode != 1 || response.get("nonce").and_then(serde_json::Value::as_str) != Some(nonce.as_str()) {
                return Err("Discord RPC acknowledgement did not match the activity update".into());
            }
            if response.get("evt").and_then(serde_json::Value::as_str) == Some("ERROR") {
                let message = response.get("data")
                    .and_then(|data| data.get("message"))
                    .and_then(serde_json::Value::as_str)
                    .unwrap_or("The client rejected the activity");
                return Err(format!("Discord RPC rejected the activity: {message}"));
            }
            Ok(())
        });
    if let Err(error) = result {
        *connection = None;
        return Err(format!("Could not update Discord status: {error}"));
    }
    Ok(())
}

#[cfg(not(unix))]
fn send_discord_presence(
    _connection: &mut Option<DiscordConnection>,
    _client_id: &str,
    _details_template: &str,
    _state_template: &str,
    _custom_phrase: &str,
    _title: &str,
    _artist: &str,
    _playback_state: &str,
) -> Result<(), String> {
    Err("Discord Rich Presence is currently supported on Linux desktop clients only".into())
}

#[cfg(unix)]
fn clear_discord_presence(connection: &mut Option<DiscordConnection>) {
    if let Some(current) = connection.as_mut() {
        let payload = serde_json::json!({
            "cmd": "SET_ACTIVITY",
            "args": { "pid": std::process::id(), "activity": null },
            "nonce": Uuid::new_v4().to_string()
        });
        let _ = write_discord_frame(&mut current.stream, 1, &payload);
    }
    *connection = None;
}

#[cfg(not(unix))]
fn clear_discord_presence(_connection: &mut Option<DiscordConnection>) {}

fn discord_developer_portal() -> &'static str {
    "https://discord.com/developers/applications"
}

fn update_discord_from_database(
    db: &Arc<Mutex<LibraryDatabase>>,
    connection: &Arc<Mutex<Option<DiscordConnection>>>,
    ui: &slint::Weak<MainWindow>,
    title: &str,
    artist: &str,
    playback_state: &str,
) {
    let db_lock = db.lock().unwrap();
    let enabled = db_lock.get_state_value("discord_presence_enabled").ok().flatten().as_deref() == Some("true");
    let client_id = db_lock.get_state_value("discord_client_id").ok().flatten().unwrap_or_default();
    let details = db_lock.get_state_value("discord_details_template").ok().flatten().unwrap_or_else(|| "Listening to {title}".into());
    let state = db_lock.get_state_value("discord_state_template").ok().flatten().unwrap_or_else(|| "by {artist}".into());
    let custom_phrase = db_lock.get_state_value("discord_custom_phrase").ok().flatten().unwrap_or_else(|| "Jamming out to".into());
    drop(db_lock);

    let mut connection = connection.lock().unwrap();
    let status = if enabled {
        match send_discord_presence(&mut connection, &client_id, &details, &state, &custom_phrase, title, artist, playback_state) {
            Ok(()) => "Connected to a compatible Discord client.".to_string(),
            Err(error) => {
                eprintln!("Raptor Music Discord Rich Presence: {error}");
                format!("Rich Presence is waiting: {error}")
            }
        }
    } else {
        clear_discord_presence(&mut connection);
        "Rich Presence is off.".to_string()
    };
    let preview = format!(
        "{} {} · {}",
        render_presence_template(&custom_phrase, title, artist, playback_state),
        render_presence_template(&details, title, artist, playback_state),
        render_presence_template(&state, title, artist, playback_state)
    );
    let ui_weak = ui.clone();
    let _ = slint::invoke_from_event_loop(move || {
        if let Some(ui) = ui_weak.upgrade() {
            ui.set_discord_presence_status(status.into());
            ui.set_discord_presence_preview(preview.into());
        }
    });
}

fn collection_provider_label(provider: &str) -> &'static str {
    match provider {
        "audius" => "Audius",
        "soundcloud" => "SoundCloud",
        "bandcamp" => "Bandcamp",
        "spotify" => "Spotify metadata",
        "search" => "Search results",
        _ => "External catalog",
    }
}

/// Albums and artists are not separate provider endpoints for every provider.
/// Reuse the already-merged search rows so the Albums and Artists filters cover
/// Spotify, YouTube, SoundCloud, Bandcamp and Audius. Clicking a derived row
/// filters the current in-app results; nothing opens externally.
fn add_derived_albums(collections: &mut Vec<AudiusCollection>, tracks: &[UnifiedTrack]) {
    let mut seen = collections.iter()
        .map(|collection| {
            (collection.title.trim().to_lowercase(), collection.creator.trim().to_lowercase())
        })
        .collect::<HashSet<_>>();
    let mut added = 0usize;
    for track in tracks {
        if added >= 16 { break; }
        let Some(album) = track.album.as_deref().map(str::trim).filter(|album| !album.is_empty()) else {
            continue;
        };
        let artist = track.artists.first().map(|artist| artist.trim()).unwrap_or("");
        if !seen.insert((album.to_lowercase(), artist.to_lowercase())) {
            continue;
        }
        collections.push(AudiusCollection {
            id: format!("search-album-{added}"),
            title: album.to_string(),
            creator: artist.to_string(),
            kind: "Album".into(),
            provider: "search".into(),
            external_url: None,
            artwork_url: unified_track_artwork_url(track),
        });
        added += 1;
    }
}

fn add_derived_artists(artists: &mut Vec<AudiusArtist>, tracks: &[UnifiedTrack]) {
    let mut seen = artists.iter()
        .map(|artist| artist.name.trim().to_lowercase())
        .collect::<HashSet<_>>();
    let mut added = 0usize;
    for track in tracks {
        if added >= 16 { break; }
        for name in &track.artists {
            let name = name.trim();
            if name.is_empty() || !seen.insert(name.to_lowercase()) {
                continue;
            }
            artists.push(AudiusArtist {
                id: format!("search-artist-{added}"),
                name: name.to_string(),
                handle: name.to_lowercase().replace(' ', "-"),
                provider: "search".into(),
                external_url: None,
                artwork_url: unified_track_artwork_url(track),
                followers: None,
                track_count: None,
            });
            added += 1;
            if added >= 16 { break; }
        }
    }
}

fn split_page_result(
    result: Result<ProviderSearchPage, String>,
) -> (ProviderSearchPage, Option<String>) {
    match result {
        Ok(page) => (page, None),
        Err(error) => (ProviderSearchPage::default(), Some(error)),
    }
}

fn page_entities(page: &ProviderSearchPage) -> (Vec<AudiusArtist>, Vec<AudiusCollection>) {
    let artists = page.artists.iter().cloned().map(Into::into).collect();
    let mut collections = page.albums.iter().cloned().map(Into::into).collect::<Vec<_>>();
    collections.extend(page.playlists.iter().cloned().map(Into::into));
    (artists, collections)
}

fn artist_provider_rank(artist: &AudiusArtist) -> u8 {
    let provider_rank = match artist.provider.as_str() {
        "audius" => 4,
        "soundcloud" => 3,
        "bandcamp" => 2,
        "spotify" => 1,
        _ => 0,
    };
    // A same-named profile with a known playable catalogue should beat one
    // that is known to be empty (for example an empty Audius artist versus a
    // SoundCloud profile with tracks). Unknown counts sit in between, and
    // derived search-only artists always rank below real provider rows.
    let catalogue_rank = match artist.provider.as_str() {
        "search" => 0,
        _ => match artist.track_count {
            Some(0) => 0,
            Some(_) => 2,
            None => 1,
        },
    };
    catalogue_rank * 10 + provider_rank
}

fn collection_provider_rank(provider: &str) -> u8 {
    match provider {
        "audius" | "soundcloud" | "bandcamp" => 3,
        "spotify" => 1,
        _ => 0,
    }
}

fn entity_key(value: &str) -> String {
    value.trim().to_lowercase().split_whitespace().collect::<Vec<_>>().join(" ")
}

fn merge_online_artists(existing: &mut Vec<AudiusArtist>, incoming: Vec<AudiusArtist>) {
    let mut merged: Vec<AudiusArtist> = Vec::new();
    let mut positions: HashMap<String, usize> = HashMap::new();
    for mut artist in existing.drain(..).chain(incoming) {
        if artist.name.trim().is_empty() {
            continue;
        }
        let key = entity_key(&artist.name);
        if let Some(&index) = positions.get(&key) {
            if artist_provider_rank(&artist) > artist_provider_rank(&merged[index]) {
                // Prefer the better catalogue row, but keep artwork and links
                // from the other provider when the winner has none.
                if artist.artwork_url.is_none() {
                    artist.artwork_url = merged[index].artwork_url.clone();
                }
                if artist.external_url.is_none() {
                    artist.external_url = merged[index].external_url.clone();
                }
                if artist.followers.is_none() {
                    artist.followers = merged[index].followers;
                }
                if artist.track_count.is_none() {
                    artist.track_count = merged[index].track_count;
                }
                merged[index] = artist;
            } else {
                if merged[index].artwork_url.is_none() && artist.artwork_url.is_some() {
                    merged[index].artwork_url = artist.artwork_url;
                }
                if merged[index].external_url.is_none() && artist.external_url.is_some() {
                    merged[index].external_url = artist.external_url;
                }
                if merged[index].followers.is_none() {
                    merged[index].followers = artist.followers;
                }
                if merged[index].track_count.is_none() {
                    merged[index].track_count = artist.track_count;
                }
            }
        } else if merged.len() < MAX_CATALOG_ARTISTS {
            positions.insert(key, merged.len());
            merged.push(artist);
        }
    }
    *existing = merged;
}

fn merge_online_collections(existing: &mut Vec<AudiusCollection>, incoming: Vec<AudiusCollection>) {
    let mut merged: Vec<AudiusCollection> = Vec::new();
    let mut positions: HashMap<String, usize> = HashMap::new();
    for mut collection in existing.drain(..).chain(incoming) {
        if collection.title.trim().is_empty() {
            continue;
        }
        let key = format!(
            "{}\u{1f}{}",
            entity_key(&collection.title),
            entity_key(&collection.creator)
        );
        if let Some(&index) = positions.get(&key) {
            if collection_provider_rank(&collection.provider)
                > collection_provider_rank(&merged[index].provider)
            {
                // Keep cover art and links when the higher-ranked provider did
                // not return them; duplicates should gain data, not lose it.
                if collection.artwork_url.is_none() {
                    collection.artwork_url = merged[index].artwork_url.clone();
                }
                if collection.external_url.is_none() {
                    collection.external_url = merged[index].external_url.clone();
                }
                merged[index] = collection;
            } else {
                if merged[index].artwork_url.is_none() && collection.artwork_url.is_some() {
                    merged[index].artwork_url = collection.artwork_url;
                }
                if merged[index].external_url.is_none() && collection.external_url.is_some() {
                    merged[index].external_url = collection.external_url;
                }
            }
        } else if merged.len() < MAX_CATALOG_COLLECTIONS {
            positions.insert(key, merged.len());
            merged.push(collection);
        }
    }
    *existing = merged;
}

/// Accumulates search rows page by page with a hard track cap. Equivalent
/// tracks merge by ISRC or normalized title/artist/duration, and a playable
/// copy replaces a metadata-only copy without moving the row.
struct TrackAccumulator {
    tracks: Vec<UnifiedTrack>,
    by_key: HashMap<String, usize>,
    by_isrc: HashMap<String, usize>,
}

impl TrackAccumulator {
    fn new(tracks: Vec<UnifiedTrack>) -> Self {
        let mut accumulator = Self {
            tracks: Vec::with_capacity(tracks.len().min(MAX_CATALOG_TRACKS)),
            by_key: HashMap::new(),
            by_isrc: HashMap::new(),
        };
        accumulator.extend(tracks);
        accumulator
    }

    fn extend(&mut self, tracks: Vec<UnifiedTrack>) {
        for track in tracks {
            self.push(track);
        }
    }

    fn push(&mut self, track: UnifiedTrack) {
        let key = dedup_key(&track);
        let isrc = track
            .isrc
            .as_deref()
            .map(|value| value.trim().to_ascii_lowercase())
            .filter(|value| !value.is_empty());
        let existing = self
            .by_key
            .get(&key)
            .copied()
            .or_else(|| isrc.as_ref().and_then(|value| self.by_isrc.get(value).copied()));
        if let Some(index) = existing {
            self.by_key.entry(key).or_insert(index);
            let new_rank = playback_access_rank(track.access);
            let old_rank = playback_access_rank(self.tracks[index].access);
            if new_rank > old_rank {
                let mut replacement = track;
                fill_track_metadata(&mut replacement, &self.tracks[index]);
                self.tracks[index] = replacement;
                if let Some(value) = self.tracks[index]
                    .isrc
                    .as_deref()
                    .map(|value| value.trim().to_ascii_lowercase())
                    .filter(|value| !value.is_empty())
                {
                    self.by_isrc.insert(value, index);
                }
            } else {
                fill_track_metadata(&mut self.tracks[index], &track);
            }
            return;
        }
        if self.tracks.len() >= MAX_CATALOG_TRACKS {
            return;
        }
        let index = self.tracks.len();
        self.by_key.insert(key, index);
        if let Some(value) = isrc {
            self.by_isrc.insert(value, index);
        }
        self.tracks.push(track);
    }
}

fn format_catalog_status(
    totals: &[usize; 5],
    errors: &[Option<String>; 5],
    track_count: usize,
    artist_count: usize,
    collection_count: usize,
    podcast_count: usize,
    broadened: bool,
    derived_albums: usize,
    derived_artists: usize,
    artist_results_error: bool,
    loading_more: bool,
) -> String {
    let mut status = format!(
        "{track_count} tracks · {artist_count} artists · {collection_count} albums and playlists · {podcast_count} podcasts"
    );
    if broadened {
        status.push_str(" · broader punctuation match");
    }
    if derived_albums > 0 || derived_artists > 0 {
        status.push_str(&format!(
            " · {derived_albums} albums and {derived_artists} artists from these results"
        ));
    }
    let providers = [
        ("Spotify", " tracks", "Spotify search failed"),
        ("SoundCloud", " tracks", "SoundCloud search failed"),
        ("YouTube", " videos", "YouTube search failed"),
        ("Audius", " tracks", "Audius search failed"),
        ("Bandcamp", " tracks", "Bandcamp search failed"),
    ];
    for (index, (label, noun, error_prefix)) in providers.iter().enumerate() {
        if totals[index] > 0 {
            status.push_str(&format!(" · {} {label}{noun}", totals[index]));
        } else if let Some(error) = &errors[index] {
            status.push_str(&format!(" · {error_prefix}: {}", short_error(error)));
        }
    }
    if track_count == 0 && artist_count == 0 && collection_count == 0 && podcast_count == 0 {
        let problems = providers
            .iter()
            .enumerate()
            .filter_map(|(index, (label, _, _))| {
                errors[index]
                    .as_ref()
                    .map(|error| format!("{label} search failed ({})", short_error(error)))
            })
            .collect::<Vec<_>>();
        if problems.is_empty() {
            status = "No matching tracks, artists, albums, playlists or podcasts found".to_string();
        } else {
            status = format!("No matching tracks found · {}", problems.join(" · "));
        }
    }
    if artist_results_error {
        status.push_str(" · Some artist results are unavailable");
    }
    if loading_more {
        status.push_str(" · loading more…");
    }
    status
}

#[allow(dead_code)]
fn search_audius_collections(query: &str) -> Result<Vec<AudiusCollection>, String> {
    let adapter = provider_runtime().audius.as_ref().map_err(Clone::clone)?;
    adapter
        .search_collections(query, None)
        .map(|collections| collections.into_iter().map(Into::into).collect())
        .map_err(|error| error.to_string())
}

fn fetch_audius_collection_tracks(collection: &AudiusCollection) -> Result<Vec<UnifiedTrack>, String> {
    provider_runtime().load_collection(collection)
}

#[allow(dead_code)]
fn search_audius_artists(query: &str, sort_method: &str) -> Result<Vec<AudiusArtist>, String> {
    let adapter = provider_runtime().audius.as_ref().map_err(Clone::clone)?;
    let sort = catalog_search_sort(sort_method);
    let mut artists = Vec::new();
    let mut seen = HashSet::new();
    for offset in [0_u32, 50] {
        let page = adapter
            .search_artists_page(query, offset, 50, sort, None)
            .map_err(|error| error.to_string())?;
        let page_len = page.artists.len();
        for artist in page.artists {
            if seen.insert(artist.id.clone()) {
                artists.push(artist.into());
            }
            if artists.len() >= MAX_CATALOG_ARTISTS {
                return Ok(artists);
            }
        }
        if page_len < 50 {
            break;
        }
    }
    Ok(artists)
}

fn fetch_audius_artist_profile(artist: &AudiusArtist) -> Result<AudiusArtistProfile, String> {
    provider_runtime().load_artist_profile(artist)
}

/// A later-page loader that runs after the first search page is on screen.
/// It stops when the query changes, when the user starts another search, at
/// each provider's page limit, or at the total catalog cap.
struct CatalogContinuation {
    ui: slint::Weak<MainWindow>,
    generation: Arc<AtomicU64>,
    request_generation: u64,
    cancel: CancelToken,
    query: String,
    sort: SearchSort,
    scope: SearchScope,
    tracks: Vec<UnifiedTrack>,
    artists: Vec<AudiusArtist>,
    collections: Vec<AudiusCollection>,
    shared_tracks: Arc<Mutex<Vec<UnifiedTrack>>>,
    shared_artists: Arc<Mutex<Vec<AudiusArtist>>>,
    shared_collections: Arc<Mutex<Vec<AudiusCollection>>>,
    counts: [usize; 5],
    errors: [Option<String>; 5],
    next_offsets: [Option<u32>; 5],
    extra_pages: [u32; 5],
    podcast_count: usize,
    broadened: bool,
    artist_results_error: bool,
}

fn catalog_has_more(continuation: &CatalogContinuation) -> bool {
    continuation.tracks.len() < MAX_CATALOG_TRACKS
        && (0..TRACK_PROVIDER_KEYS.len()).any(|index| {
            continuation.extra_pages[index] < TRACK_PROVIDER_MAX_PAGES[index]
                && continuation.next_offsets[index].is_some()
        })
}

fn continuation_derived_counts(
    collections: &[AudiusCollection],
    artists: &[AudiusArtist],
) -> (usize, usize) {
    (
        collections.iter().filter(|item| item.provider == "search").count(),
        artists.iter().filter(|artist| artist.provider == "search").count(),
    )
}

fn publish_online_catalog(
    ui: &slint::Weak<MainWindow>,
    generation: &Arc<AtomicU64>,
    request_generation: u64,
    shared_tracks: &Arc<Mutex<Vec<UnifiedTrack>>>,
    shared_artists: &Arc<Mutex<Vec<AudiusArtist>>>,
    shared_collections: &Arc<Mutex<Vec<AudiusCollection>>>,
    next_tracks: Vec<UnifiedTrack>,
    next_artists: Vec<AudiusArtist>,
    next_collections: Vec<AudiusCollection>,
    status: String,
) {
    *shared_tracks.lock().unwrap() = next_tracks.clone();
    *shared_artists.lock().unwrap() = next_artists.clone();
    *shared_collections.lock().unwrap() = next_collections.clone();
    let ui_weak = ui.clone();
    let generation = Arc::clone(generation);
    let _ = slint::invoke_from_event_loop(move || {
        if let Some(ui) = ui_weak.upgrade() {
            if generation.load(Ordering::Acquire) == request_generation {
                let track_rows = unified_tracks_to_slint(&next_tracks);
                let artist_rows = artist_track_rows(&next_artists);
                let collection_rows = collection_track_rows(&next_collections);
                ui.set_online_track_list(slint::ModelRc::new(slint::VecModel::from(track_rows)));
                ui.set_online_artist_list(slint::ModelRc::new(slint::VecModel::from(artist_rows)));
                ui.set_online_collection_list(slint::ModelRc::new(slint::VecModel::from(collection_rows)));
                ui.set_online_search_status(status.into());
            }
        }
    });
}

fn run_catalog_continuation(mut cont: CatalogContinuation) {
    if !catalog_has_more(&cont) {
        return;
    }
    let mut pending_artwork: Vec<String> = Vec::new();
    loop {
        if cont.generation.load(Ordering::Acquire) != cont.request_generation || cont.cancel.is_cancelled() {
            return;
        }
        if !catalog_has_more(&cont) {
            break;
        }
        let active = (0..TRACK_PROVIDER_KEYS.len())
            .filter_map(|index| {
                if cont.extra_pages[index] < TRACK_PROVIDER_MAX_PAGES[index] {
                    cont.next_offsets[index].map(|offset| (index, offset))
                } else {
                    None
                }
            })
            .collect::<Vec<_>>();
        if active.is_empty() {
            break;
        }
        {
            let (derived_albums, derived_artists) =
                continuation_derived_counts(&cont.collections, &cont.artists);
            let status = format_catalog_status(
                &cont.counts,
                &cont.errors,
                cont.tracks.len(),
                cont.artists.len(),
                cont.collections.len(),
                cont.podcast_count,
                cont.broadened,
                derived_albums,
                derived_artists,
                cont.artist_results_error,
                true,
            );
            let ui_weak = cont.ui.clone();
            let generation = Arc::clone(&cont.generation);
            let request_generation = cont.request_generation;
            let _ = slint::invoke_from_event_loop(move || {
                if let Some(ui) = ui_weak.upgrade() {
                    if generation.load(Ordering::Acquire) == request_generation {
                        ui.set_online_search_status(status.into());
                    }
                }
            });
        }
        let mut handles = Vec::new();
        for (index, offset) in active {
            let query = cont.query.clone();
            let cancel = cont.cancel.clone();
            let sort = cont.sort;
            handles.push((
                index,
                offset,
                std::thread::spawn(move || load_provider_page(index, &query, sort, offset, &cancel)),
            ));
        }
        let mut round_tracks = Vec::new();
        let mut changed = false;
        for (index, offset, handle) in handles {
            let result = handle.join().unwrap_or_else(|_| {
                Err(format!("{} search worker stopped unexpectedly", TRACK_PROVIDER_LABELS[index]))
            });
            if cont.generation.load(Ordering::Acquire) != cont.request_generation || cont.cancel.is_cancelled() {
                return;
            }
            cont.extra_pages[index] = cont.extra_pages[index].saturating_add(1);
            match result {
                Ok(page) => {
                    cont.counts[index] = cont.counts[index].saturating_add(page.tracks.len());
                    cont.next_offsets[index] = page
                        .next_offset
                        .filter(|next| *next != offset && *next > offset);
                    let (artists, collections) = page_entities(&page);
                    if !artists.is_empty() || !collections.is_empty() {
                        merge_online_artists(&mut cont.artists, artists);
                        merge_online_collections(&mut cont.collections, collections);
                        changed = true;
                    }
                    if !page.tracks.is_empty() {
                        pending_artwork.extend(page.tracks.iter().filter_map(unified_track_artwork_url));
                        round_tracks.extend(page.tracks);
                        changed = true;
                    }
                }
                Err(error) => {
                    if cont.cancel.is_cancelled() {
                        return;
                    }
                    cont.errors[index] = Some(error);
                    cont.next_offsets[index] = None;
                }
            }
        }
        if !round_tracks.is_empty() {
            let refined = refine_online_results(round_tracks, &cont.query, cont.scope);
            let mut accumulator = TrackAccumulator::new(std::mem::take(&mut cont.tracks));
            accumulator.extend(refined);
            cont.tracks = accumulator.tracks;
            add_derived_albums(&mut cont.collections, &cont.tracks);
            add_derived_artists(&mut cont.artists, &cont.tracks);
            cont.collections.truncate(MAX_CATALOG_COLLECTIONS);
            cont.artists.truncate(MAX_CATALOG_ARTISTS);
        }
        if changed {
            pending_artwork.extend(cont.artists.iter().filter_map(|artist| artist.artwork_url.clone()));
            pending_artwork.extend(cont.collections.iter().filter_map(|item| item.artwork_url.clone()));
            let remaining = prefetch_artwork_urls_until(
                std::mem::take(&mut pending_artwork),
                Some(Instant::now() + Duration::from_millis(700)),
            );
            pending_artwork = remaining;
            if cont.generation.load(Ordering::Acquire) != cont.request_generation || cont.cancel.is_cancelled() {
                return;
            }
            let (derived_albums, derived_artists) =
                continuation_derived_counts(&cont.collections, &cont.artists);
            let status = format_catalog_status(
                &cont.counts,
                &cont.errors,
                cont.tracks.len(),
                cont.artists.len(),
                cont.collections.len(),
                cont.podcast_count,
                cont.broadened,
                derived_albums,
                derived_artists,
                cont.artist_results_error,
                catalog_has_more(&cont),
            );
            publish_online_catalog(
                &cont.ui,
                &cont.generation,
                cont.request_generation,
                &cont.shared_tracks,
                &cont.shared_artists,
                &cont.shared_collections,
                cont.tracks.clone(),
                cont.artists.clone(),
                cont.collections.clone(),
                status,
            );
        }
    }
    if cont.generation.load(Ordering::Acquire) != cont.request_generation || cont.cancel.is_cancelled() {
        return;
    }
    pending_artwork.extend(cont.tracks.iter().filter_map(unified_track_artwork_url));
    pending_artwork.extend(cont.artists.iter().filter_map(|artist| artist.artwork_url.clone()));
    pending_artwork.extend(cont.collections.iter().filter_map(|item| item.artwork_url.clone()));
    let remaining = prefetch_artwork_urls_until(
        pending_artwork,
        Some(Instant::now() + Duration::from_millis(800)),
    );
    let (derived_albums, derived_artists) =
        continuation_derived_counts(&cont.collections, &cont.artists);
    let status = format_catalog_status(
        &cont.counts,
        &cont.errors,
        cont.tracks.len(),
        cont.artists.len(),
        cont.collections.len(),
        cont.podcast_count,
        cont.broadened,
        derived_albums,
        derived_artists,
        cont.artist_results_error,
        false,
    );
    if !remaining.is_empty() {
        // Late covers for continuation rows must repaint the lists after they
        // land; otherwise the final page stays on letter tiles until the next
        // search. The generation guard drops the repaint if the user opened a
        // collection or started a newer search in the meantime.
        let ui = cont.ui.clone();
        let generation = Arc::clone(&cont.generation);
        let request_generation = cont.request_generation;
        let shared_tracks = Arc::clone(&cont.shared_tracks);
        let shared_artists = Arc::clone(&cont.shared_artists);
        let shared_collections = Arc::clone(&cont.shared_collections);
        let cancel = cont.cancel.clone();
        let tracks_snapshot = cont.tracks.clone();
        let artists_snapshot = cont.artists.clone();
        let collections_snapshot = cont.collections.clone();
        let status_after_art = status.clone();
        std::thread::spawn(move || {
            prefetch_artwork_urls(remaining);
            if generation.load(Ordering::Acquire) != request_generation || cancel.is_cancelled() {
                return;
            }
            publish_online_catalog(
                &ui,
                &generation,
                request_generation,
                &shared_tracks,
                &shared_artists,
                &shared_collections,
                tracks_snapshot,
                artists_snapshot,
                collections_snapshot,
                status_after_art,
            );
        });
    }
    let CatalogContinuation {
        ui,
        generation,
        request_generation,
        shared_tracks,
        shared_artists,
        shared_collections,
        tracks,
        artists,
        collections,
        ..
    } = cont;
    publish_online_catalog(
        &ui,
        &generation,
        request_generation,
        &shared_tracks,
        &shared_artists,
        &shared_collections,
        tracks,
        artists,
        collections,
        status,
    );
}

/// Runs the first page for every track provider in parallel. Each finished
/// provider is reported through `on_result` at once so the UI can show partial
/// results. Provider workers never panic into the caller: a stopped worker
/// becomes an ordinary error so the other catalogues still publish.
fn run_track_provider_searches_cancellable(
    query: &str,
    sort_method: &str,
    cancel: &CancelToken,
    mut on_result: impl FnMut(usize, &Result<ProviderSearchPage, String>),
) -> TrackProviderResults {
    let sort = catalog_search_sort(sort_method);
    let query = query.to_string();
    let (sender, receiver) = std::sync::mpsc::channel();
    let mut handles = Vec::new();
    for index in 0..TRACK_PROVIDER_KEYS.len() {
        let worker_query = query.clone();
        let worker_cancel = cancel.clone();
        let worker_sender = sender.clone();
        handles.push((
            index,
            std::thread::spawn(move || {
                let result = load_provider_page(index, &worker_query, sort, 0, &worker_cancel);
                let _ = worker_sender.send((index, result));
            }),
        ));
    }
    drop(sender);
    let mut pages: Vec<Option<Result<ProviderSearchPage, String>>> =
        (0..TRACK_PROVIDER_KEYS.len()).map(|_| None).collect();
    for _ in 0..TRACK_PROVIDER_KEYS.len() {
        let Ok((index, result)) = receiver.recv() else { break };
        if index < pages.len() {
            on_result(index, &result);
            pages[index] = Some(result);
        }
    }
    for (index, handle) in handles {
        if handle.join().is_err() && pages.get(index).is_some_and(Option::is_none) {
            pages[index] = Some(Err(format!(
                "{} search worker stopped unexpectedly",
                TRACK_PROVIDER_LABELS[index]
            )));
        }
    }
    let mut pages = pages.into_iter().map(|page| {
        page.unwrap_or_else(|| Err("Search worker stopped unexpectedly".to_string()))
    });
    let mut next = |label: &str| {
        pages.next().unwrap_or_else(|| Err(format!("{label} search worker stopped unexpectedly")))
    };
    TrackProviderResults {
        spotify: next("Spotify"),
        soundcloud: next("SoundCloud"),
        youtube: next("YouTube"),
        audius: next("Audius"),
        bandcamp: next("Bandcamp"),
    }
}


/// Shortens a provider error for the status line.
fn short_error(error: &str) -> String {
    let trimmed = error.trim();
    if trimmed.chars().count() <= 200 {
        trimmed.to_owned()
    } else {
        format!("{}...", trimmed.chars().take(195).collect::<String>())
    }
}

/// The interface stops waiting just after the audio engine's own load
/// deadline. Keeping it derived from `LOAD_TIMEOUT` means the two budgets can
/// never drift apart and abandon a working download from the UI side. The
/// extra margin also covers the Spotify result's YouTube match, which runs
/// before the Play command is sent, so the engine's specific error always
/// wins over this generic fail-safe.
const SESSION_FAILSAFE: Duration =
    Duration::from_secs(raptor_audio::player::LOAD_TIMEOUT.as_secs() + 30);

/// A Play command the engine has not even picked up (it is still Idle) is not
/// going to start. The window covers the Spotify result's YouTube match search,
/// which runs before the Play command is sent.
const IDLE_COMMAND_GRACE: Duration = Duration::from_secs(45);

/// Why the interface should stop waiting for a claimed playback session.
///
/// The audio engine reports its own load timeout and sends a failure event, so
/// this fail-safe sits just beyond it. It deliberately keys off the session
/// token and elapsed time instead of trusting the engine to record `Loading`:
/// an audio worker that is wedged before it gets that far would otherwise
/// leave the interface showing "Loading" forever. A session that never leaves
/// Idle means the command was never picked up at all.
///
/// A session that is actually playing (or paused by the user) is never
/// stalled, however long the track is: the load deadline only applies while
/// the engine is still loading.
fn stalled_session_reason(state: PlayerState, waited: Duration) -> Option<&'static str> {
    match state {
        PlayerState::Loading if waited > SESSION_FAILSAFE => Some(
            "This track took too long to load. Check your connection or try another source.",
        ),
        PlayerState::Idle if waited > IDLE_COMMAND_GRACE => {
            Some("The audio engine did not start this track. Try it again or pick another track.")
        }
        _ => None,
    }
}

/// How well a result can actually be played in the app. When the same
/// track turns up on more than one provider, the merge keeps the variant
/// that plays best: native audio first, then an embedded player, then a
/// short preview, then opening another app.
fn playback_access_rank(access: PlaybackAccess) -> u8 {
    match access {
        PlaybackAccess::DirectStream => 3,
        PlaybackAccess::EmbeddedPlayer => 2,
        PlaybackAccess::PreviewOnly => 1,
        PlaybackAccess::ExternalHandoff | PlaybackAccess::Unavailable => 0,
    }
}

/// Normalizes a title/artist pair for dedup: lowercase, letters and digits
/// only, single spaces. "KATAMARI" by "femtanyl" and "Katamari" by
/// "Femtanyl" are the same track. Duration joins the key so a different
/// version of the same song does not swallow the original.
fn dedup_key(track: &UnifiedTrack) -> String {
    fn normalize(value: &str) -> String {
        value.to_lowercase()
            .chars()
            .filter(|ch| ch.is_alphanumeric() || *ch == ' ')
            .collect::<String>()
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
    }
    // YouTube auto-generated artist channels are named "Artist - Topic".
    // They are the same artist as "Artist" on Spotify, SoundCloud, Audius and
    // Bandcamp, so strip the suffix before comparing artist names.
    let artists = track.artists.iter()
        .map(|artist| {
            let trimmed = artist.trim();
            let name = trimmed.strip_suffix(" - Topic")
                .or_else(|| trimmed.strip_suffix(" - topic"))
                .unwrap_or(trimmed);
            normalize(name)
        })
        .filter(|artist| !artist.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    let duration = track.duration_secs
        .map(|secs| secs.to_string())
        .unwrap_or_else(|| "?".to_string());
    format!(
        "{}\u{1f}{}\u{1f}{}",
        normalize(&track.title),
        artists,
        duration
    )
}

/// Fill gaps in the surviving track from a duplicate row on another provider.
/// A better playable copy wins, but it must not erase cover art, album or ISRC
/// that only the other provider supplied.
fn fill_track_metadata(target: &mut UnifiedTrack, incoming: &UnifiedTrack) {
    if target.artwork_url.is_none() && incoming.artwork_url.is_some() {
        target.artwork_url = incoming.artwork_url.clone();
    }
    if target.album.is_none() && incoming.album.is_some() {
        target.album = incoming.album.clone();
    }
    if target.isrc.is_none() && incoming.isrc.is_some() {
        target.isrc = incoming.isrc.clone();
    }
}

/// Merges one result list per provider into a single list, taking one track
/// from each provider in turn. No catalogue can bury the others: a
/// mainstream hit, a SoundCloud upload, a Bandcamp release and an Audius
/// track sit side by side in the order the providers were given.
///
/// The same track on several providers collapses into one row, matched by
/// ISRC when both rows carry one, otherwise by title, artist and duration.
/// The surviving row is the one that plays best, and a track that only
/// exists on one provider is never dropped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SearchScope {
    All,
    Artist,
    Album,
    Title,
}

/// Let people narrow a search without a settings screen: `artist:`, `album:`,
/// `song:` and `track:` prefixes only affect how results are filtered. The
/// plain text after the prefix is what providers are asked for, so a scoped
/// search does not send the literal `artist:` text to every API.
fn split_scoped_query(input: &str) -> (SearchScope, String) {
    let trimmed = input.trim();
    let lower = trimmed.to_ascii_lowercase();
    for (prefix, scope) in [
        ("artist:", SearchScope::Artist),
        ("album:", SearchScope::Album),
        ("song:", SearchScope::Title),
        ("track:", SearchScope::Title),
    ] {
        if lower.starts_with(prefix) {
            return (scope, trimmed[prefix.len()..].trim().to_string());
        }
    }
    (SearchScope::All, trimmed.to_string())
}

fn search_relevance_score(track: &UnifiedTrack, needle: &str) -> u8 {
    let title = track.title.to_lowercase();
    let artist = track.artists.join(" ").to_lowercase();
    let album = track.album.as_deref().unwrap_or("").to_lowercase();
    if title == needle {
        4
    } else if artist == needle {
        3
    } else if title.starts_with(needle) {
        2
    } else if title.contains(needle) || artist.contains(needle) || album.contains(needle) {
        1
    } else {
        0
    }
}

/// Rank title/artist matches above loose keyword matches and honour an
/// explicit field scope. Provider order is preserved for equal scores, so a
/// broad search still mixes catalogues instead of becoming one-provider-only.
fn refine_online_results(
    tracks: Vec<UnifiedTrack>,
    query: &str,
    scope: SearchScope,
) -> Vec<UnifiedTrack> {
    let needle = query.trim().to_lowercase();
    if needle.is_empty() {
        return tracks;
    }
    // Punctuation is not part of a title or artist name for matching. Treat
    // "R&B" and "r b" the same, and if a scoped multi-word query is too narrow
    // for every token, keep the scoped rows that match any token instead of
    // returning an empty list.
    let tokens = search_text::tokens(&needle);
    let mut refined = tracks;
    if scope != SearchScope::All {
        let field_for = |track: &UnifiedTrack| match scope {
            SearchScope::Artist => track.artists.join(" ").to_lowercase(),
            SearchScope::Album => track.album.as_deref().unwrap_or("").to_lowercase(),
            SearchScope::Title => track.title.to_lowercase(),
            SearchScope::All => String::new(),
        };
        let all_matches = refined.iter().filter(|track| {
            let field = field_for(track);
            search_text::matches(&field, &tokens, true)
        }).cloned().collect::<Vec<_>>();
        refined = if all_matches.is_empty() && tokens.len() > 1 {
            refined.iter().filter(|track| {
                let field = field_for(track);
                search_text::matches(&field, &tokens, false)
            }).cloned().collect()
        } else {
            all_matches
        };
    }
    refined.sort_by(|left, right| {
        search_relevance_score(right, &needle)
            .cmp(&search_relevance_score(left, &needle))
    });
    refined
}

fn merge_provider_tracks(lists: Vec<Vec<UnifiedTrack>>) -> Vec<UnifiedTrack> {
    let mut merged: Vec<UnifiedTrack> = Vec::new();
    let mut by_key: HashMap<String, usize> = HashMap::new();
    let mut by_isrc: HashMap<String, usize> = HashMap::new();
    let mut indexes = vec![0usize; lists.len()];
    loop {
        let mut progressed = false;
        for (list_index, list) in lists.iter().enumerate() {
            let Some(track) = list.get(indexes[list_index]) else { continue };
            indexes[list_index] += 1;
            progressed = true;
            let isrc = track.isrc.as_deref()
                .map(str::trim)
                .filter(|isrc| !isrc.is_empty())
                .map(str::to_ascii_lowercase);
            let existing = isrc.as_ref()
                .and_then(|isrc| by_isrc.get(isrc).copied())
                .or_else(|| by_key.get(&dedup_key(track)).copied());
            match existing {
                Some(index) => {
                    if playback_access_rank(track.access)
                        > playback_access_rank(merged[index].access)
                    {
                        let mut replacement = track.clone();
                        fill_track_metadata(&mut replacement, &merged[index]);
                        merged[index] = replacement;
                    } else {
                        fill_track_metadata(&mut merged[index], track);
                    }
                }
                None => {
                    let index = merged.len();
                    if let Some(isrc) = isrc {
                        by_isrc.insert(isrc, index);
                    }
                    by_key.insert(dedup_key(track), index);
                    merged.push(track.clone());
                }
            }
        }
        if !progressed {
            break;
        }
    }
    merged
}

struct TrackProviderResults {
    spotify: Result<ProviderSearchPage, String>,
    soundcloud: Result<ProviderSearchPage, String>,
    youtube: Result<ProviderSearchPage, String>,
    audius: Result<ProviderSearchPage, String>,
    bandcamp: Result<ProviderSearchPage, String>,
}

fn provider_fallback_allowed(tracks_empty: bool, errors: &[&Option<String>]) -> bool {
    // A retry is only useful when at least one provider answered. If every
    // request failed, another round just doubles the timeout the user sees.
    tracks_empty && errors.iter().any(|error| error.is_none())
}

fn fallback_search_query(query: &str) -> Option<String> {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return None;
    }
    let normalized = search_text::normalized_query(trimmed);
    if normalized.is_empty() || normalized == trimmed.to_lowercase() {
        None
    } else {
        Some(normalized)
    }
}

/// A second, smaller provider pass for searches that only failed because the
/// query contained punctuation. It runs only when the normal pass is empty,
/// so a working query never pays for a duplicate network round.
fn fallback_provider_tracks(query: &str, sort_method: &str, cancel: &CancelToken) -> Vec<UnifiedTrack> {
    let results = run_track_provider_searches_cancellable(query, sort_method, cancel, |_, _| {});
    let spotify = results.spotify.map(|page| page.tracks).unwrap_or_default();
    let youtube = results.youtube.map(|page| page.tracks).unwrap_or_default();
    let bandcamp = results.bandcamp.map(|page| page.tracks).unwrap_or_default();
    let soundcloud = results.soundcloud.map(|page| page.tracks).unwrap_or_default();
    let audius = results.audius.map(|page| page.tracks).unwrap_or_default();
    merge_provider_tracks(vec![spotify, soundcloud, youtube, audius, bandcamp])
}

fn search_audius_tracks(query: &str, sort_method: &str) -> Result<Vec<UnifiedTrack>, String> {
    let sort = catalog_search_sort(sort_method);
    provider_runtime()
        .load_page(3, query, sort, 0, None)
        .map(|page| page.tracks)
}

#[cfg(test)]
mod discord_rpc_tests {
    use super::*;

    #[test]
    fn discord_presence_templates_replace_track_fields() {
        assert_eq!(
            render_presence_template("Now playing {title}, {artist}", "Nightcall", "Kavinsky", "Playing"),
            "Now playing Nightcall, Kavinsky"
        );
    }

    #[test]
    fn discord_presence_template_leaves_unknown_placeholders_untouched() {
        assert_eq!(
            render_presence_template("{title} {unknown}", "Track", "Artist", "Playing"),
            "Track {unknown}"
        );
    }

    #[test]
    fn discord_presence_templates_replace_playback_state() {
        assert_eq!(
            render_presence_template("{title} · {status}", "Track", "Artist", "Paused"),
            "Track · Paused"
        );
    }

    #[cfg(unix)]
    #[test]
    fn discord_rpc_frames_round_trip_json_payloads() {
        let (mut writer, mut reader) = UnixStream::pair().unwrap();
        let payload = serde_json::json!({"evt": "READY"});
        write_discord_frame(&mut writer, 2, &payload).unwrap();
        let (opcode, decoded) = read_discord_frame(&mut reader).unwrap();
        assert_eq!(opcode, 2);
        assert_eq!(decoded, payload);
    }

    #[cfg(unix)]
    #[test]
    fn discord_rpc_automatically_answers_ping_during_handshake() {
        let (mut client, mut server) = UnixStream::pair().unwrap();
        let server_thread = std::thread::spawn(move || {
            let ping = serde_json::json!({"nonce": "ping-1"});
            write_discord_frame(&mut server, 3, &ping).unwrap();
            let (opcode, pong) = read_discord_frame(&mut server).unwrap();
            assert_eq!(opcode, 4);
            assert_eq!(pong, ping);
            let ready = serde_json::json!({"evt": "READY"});
            write_discord_frame(&mut server, 2, &ready).unwrap();
        });

        let (opcode, response) = read_discord_response(&mut client).unwrap();
        assert_eq!(opcode, 2);
        assert_eq!(response.get("evt").and_then(serde_json::Value::as_str), Some("READY"));
        server_thread.join().unwrap();
    }
}

#[cfg(test)]
mod auth_refresh_tests {
    use super::*;

    #[test]
    fn token_refresh_happens_only_at_the_expiry_margin() {
        assert!(!token_refresh_required(1_800_000_000, 3_600, 1_800_000_100));
        assert!(!token_refresh_required(1_800_000_000, 3_600, 1_800_003_539));
        assert!(token_refresh_required(1_800_000_000, 3_600, 1_800_003_540));
        assert!(token_refresh_required(1_800_000_000, 3_600, 1_800_003_600));
        assert!(token_refresh_required(0, 3_600, 1_800_000_000));
        assert!(token_refresh_required(u64::MAX, 10, u64::MAX));
    }

    fn bundle(refresh_token: Option<&str>) -> token_store::StoredTokenBundle {
        token_store::StoredTokenBundle {
            saved_at_unix: 1_800_000_000,
            tokens: provider_auth::OAuthTokenResponse {
                access_token: "access".into(),
                token_type: "Bearer".into(),
                expires_in: 3_600,
                refresh_token: refresh_token.map(str::to_string),
                scope: None,
                id_token: None,
            },
        }
    }

    #[test]
    fn refresh_requires_a_non_empty_refresh_token_with_a_clear_error() {
        assert_eq!(required_refresh_token(&bundle(Some(" refresh-token "))).unwrap(), "refresh-token");
        for missing in [None, Some(""), Some("   ")] {
            let error = required_refresh_token(&bundle(missing)).unwrap_err();
            assert!(error.contains("disconnect and reconnect"));
        }
    }
}

#[cfg(test)]
mod catalog_continuation_tests {
    use super::*;

    fn artist(provider: &str, name: &str) -> AudiusArtist {
        AudiusArtist {
            id: format!("{provider}-{name}"),
            name: name.into(),
            handle: name.to_lowercase(),
            provider: provider.into(),
            external_url: None,
            artwork_url: None,
            followers: None,
            track_count: None,
        }
    }

    fn collection(provider: &str, title: &str, creator: &str) -> AudiusCollection {
        AudiusCollection {
            id: format!("{provider}-{title}"),
            title: title.into(),
            creator: creator.into(),
            kind: "Album".into(),
            provider: provider.into(),
            external_url: None,
            artwork_url: None,
        }
    }

    fn track(source: AudioSourceKind, title: &str, access: PlaybackAccess, isrc: Option<&str>) -> UnifiedTrack {
        UnifiedTrack::from_provider(
            ProviderTrackRecord {
                source,
                source_track_id: title.to_lowercase(),
                title: title.into(),
                artists: vec!["Artist".into()],
                album: None,
                artwork_url: None,
                duration_secs: Some(180),
                isrc: isrc.map(str::to_string),
            },
            access,
            match access {
                PlaybackAccess::DirectStream => PlaybackTarget::Native(PlaybackSource::RemoteStream {
                    provider_id: "test".into(),
                    provider_track_id: title.to_lowercase(),
                }),
                PlaybackAccess::ExternalHandoff => PlaybackTarget::ExternalHandoff {
                    url: "https://open.spotify.com/track/test".into(),
                },
                _ => PlaybackTarget::Unavailable,
            },
        )
    }

    #[test]
    fn collection_rows_name_the_actual_catalog_provider() {
        assert_eq!(collection_provider_label("audius"), "Audius");
        assert_eq!(collection_provider_label("soundcloud"), "SoundCloud");
        assert_eq!(collection_provider_label("bandcamp"), "Bandcamp");
        assert_eq!(collection_provider_label("spotify"), "Spotify metadata");
        assert_eq!(collection_provider_label("search"), "Search results");
        assert_eq!(collection_provider_label("unknown"), "External catalog");
    }

    #[test]
    fn split_page_result_keeps_errors_without_inventing_rows() {
        let (page, error) = split_page_result(Err("provider failed".into()));
        assert!(page.tracks.is_empty());
        assert_eq!(error.as_deref(), Some("provider failed"));
        let (page, error) = split_page_result(Ok(ProviderSearchPage::default()));
        assert!(page.tracks.is_empty());
        assert!(error.is_none());
    }

    #[test]
    fn entity_merge_deduplicates_and_prefers_real_providers_over_derived_rows() {
        let mut artists = vec![artist("search", "Daft Punk"), artist("spotify", "Daft Punk")];
        merge_online_artists(&mut artists, vec![artist("audius", "daft punk"), artist("spotify", "Daft Punk")]);
        assert_eq!(artists.len(), 1);
        assert_eq!(artists[0].provider, "audius");

        let mut collections = vec![collection("search", "Discovery", "Daft Punk")];
        merge_online_collections(
            &mut collections,
            vec![collection("bandcamp", "Discovery", "Daft Punk"), collection("bandcamp", "Homework", "Daft Punk")],
        );
        assert_eq!(collections.len(), 2);
        assert_eq!(collections[0].provider, "bandcamp");
        assert_eq!(collections[0].title, "Discovery");
        assert_eq!(collections[1].title, "Homework");
    }

    #[test]
    fn artist_merge_prefers_a_profile_with_tracks_and_keeps_its_counts() {
        let mut empty_audius = artist("audius", "Daft Punk");
        empty_audius.track_count = Some(0);
        let mut active_soundcloud = artist("soundcloud", "Daft Punk");
        active_soundcloud.track_count = Some(216);
        active_soundcloud.followers = Some(142062);
        let mut artists = vec![empty_audius];
        merge_online_artists(&mut artists, vec![active_soundcloud]);
        assert_eq!(artists.len(), 1);
        assert_eq!(artists[0].provider, "soundcloud");
        assert_eq!(artists[0].track_count, Some(216));
        assert_eq!(artists[0].followers, Some(142062));

        let catalog: AudiusArtist = CatalogArtist {
            provider: "soundcloud".into(),
            id: "7".into(),
            name: "Daft Punk".into(),
            handle: "daftpunk".into(),
            artwork_url: None,
            external_url: None,
            followers: Some(142062),
            track_count: Some(216),
        }.into();
        assert_eq!(catalog.followers, Some(142062));
        assert_eq!(catalog.track_count, Some(216));
    }

    #[test]
    fn track_accumulator_deduplicates_and_replaces_metadata_only_with_playable_copy() {
        let spotify = track(AudioSourceKind::Spotify, "One More Time", PlaybackAccess::ExternalHandoff, None);
        let soundcloud = track(AudioSourceKind::SoundCloud, "one more time", PlaybackAccess::DirectStream, None);
        let duplicate = track(AudioSourceKind::SoundCloud, "one more time", PlaybackAccess::DirectStream, None);
        let different_version = track(AudioSourceKind::SoundCloud, "One More Time", PlaybackAccess::DirectStream, None);
        let mut different_version = different_version;
        different_version.duration_secs = Some(240);

        let mut accumulator = TrackAccumulator::new(vec![spotify]);
        accumulator.extend(vec![soundcloud, duplicate, different_version]);
        assert_eq!(accumulator.tracks.len(), 2);
        assert_eq!(accumulator.tracks[0].source, AudioSourceKind::SoundCloud);
        assert_eq!(accumulator.tracks[0].access, PlaybackAccess::DirectStream);
        assert_eq!(accumulator.tracks[1].duration_secs, Some(240));
    }

    #[test]
    fn track_accumulator_matches_isrc_across_providers_and_keeps_the_cap() {
        let first = track(AudioSourceKind::Spotify, "Different Title", PlaybackAccess::ExternalHandoff, Some("USABC2600001"));
        let second = track(AudioSourceKind::SoundCloud, "Other Title", PlaybackAccess::DirectStream, Some("usabc2600001"));
        let mut accumulator = TrackAccumulator::new(vec![first]);
        accumulator.extend(vec![second]);
        assert_eq!(accumulator.tracks.len(), 1);
        assert_eq!(accumulator.tracks[0].source, AudioSourceKind::SoundCloud);
    }

    #[test]
    fn status_names_counts_failures_and_loading_suffix() {
        let status = format_catalog_status(
            &[20, 0, 5, 100, 10],
            &[None, Some("SoundCloud search request failed".into()), None, None, None],
            100,
            4,
            7,
            1,
            false,
            2,
            1,
            false,
            true,
        );
        assert!(status.contains("100 tracks"));
        assert!(status.contains("20 Spotify tracks"));
        assert!(status.contains("SoundCloud search failed"));
        assert!(status.contains("2 albums and 1 artists from these results"));
        assert!(status.ends_with("loading more…"));
        let final_status = format_catalog_status(
            &[0, 0, 0, 0, 0],
            &[Some("Spotify search request failed".into()), None, None, None, None],
            0,
            0,
            0,
            0,
            false,
            0,
            0,
            false,
            false,
        );
        assert!(final_status.contains("No matching tracks found"));
        assert!(final_status.contains("Spotify search failed"));
    }

    #[test]
    fn short_error_keeps_short_messages_and_trims_long_ones() {
        assert_eq!(short_error("Spotify search failed"), "Spotify search failed");
        let long = "x".repeat(200);
        assert_eq!(short_error(&long).chars().count(), 200);
        let longer = "x".repeat(300);
        assert_eq!(short_error(&longer).chars().count(), 198);
        assert!(short_error(&longer).ends_with("..."));
    }
}


/// Play a home-shelf track by appending it to the queue first, so skipping and
/// the persistent queue continue to work exactly as they do from search.
fn play_from_home(
    ui: &MainWindow,
    player: &Arc<AudioPlayer>,
    db: &Arc<Mutex<LibraryDatabase>>,
    track: UnifiedTrack,
    active_session_token: &Arc<Mutex<Option<Uuid>>>,
    active_entry: &Arc<Mutex<Option<Uuid>>>,
) {
    let entry_id = Uuid::new_v4();
    {
        let db_lock = db.lock().unwrap();
        let _ = db_lock.upsert_unified_track(&track);
        let mut queue = db_lock.get_queue().unwrap_or_default();
        queue.push(QueueEntry {
            queue_entry_id: entry_id,
            track_id: track.id,
            position: queue.len() as i32,
        });
        let _ = db_lock.save_queue(&queue);
    }
    play_track_now(
        ui,
        player,
        db,
        track,
        entry_id,
        Uuid::new_v4(),
        active_session_token,
        active_entry,
    );
}

/// Build the queue manager view over the saved queue rows and apply the
/// failed-row set. Next, Previous, natural advance and failure recovery all
/// use this so they agree on which rows are playable.
fn queue_manager_for(
    queue: &[QueueEntry],
    cursor: Option<usize>,
    failed: &HashSet<Uuid>,
) -> QueueManager {
    let mut manager = QueueManager::new(queue.len(), cursor);
    for (index, entry) in queue.iter().enumerate() {
        if failed.contains(&entry.queue_entry_id) {
            manager.mark_failed(index);
        }
    }
    manager
}

/// Pick the row the Previous button should play. The effective row is the
/// playing row, or the selected row when nothing is playing. A failed row is
/// never restarted; Previous steps back to the prior playable row instead.
fn previous_queue_target(
    queue: &[QueueEntry],
    base: usize,
    position_secs: f64,
    restart_window_secs: f64,
    failed: &HashSet<Uuid>,
) -> Option<usize> {
    if base >= queue.len() {
        return None;
    }
    let mut manager = queue_manager_for(queue, Some(base), failed);
    if failed.contains(&queue[base].queue_entry_id) {
        return manager.previous_manual();
    }
    match decide_previous(queue.len(), Some(base), position_secs, restart_window_secs) {
        Some(PreviousAction::RestartCurrent) => Some(base),
        Some(PreviousAction::PlayPrevious(_)) => manager.previous_manual(),
        None => None,
    }
}

#[cfg(test)]
mod queue_manager_for_tests {
    use super::*;

    fn entry(position: i32) -> QueueEntry {
        QueueEntry {
            queue_entry_id: Uuid::new_v4(),
            track_id: Uuid::new_v4(),
            position,
        }
    }

    #[test]
    fn failed_rows_are_skipped_by_next_previous_natural_advance_and_recovery() {
        let queue = vec![entry(0), entry(1), entry(2)];
        let failed = HashSet::from([queue[1].queue_entry_id]);

        let mut manager = queue_manager_for(&queue, Some(0), &failed);
        assert_eq!(manager.next_manual(), Some(2));
        assert_eq!(manager.previous_manual(), Some(0));
        let mut manager = queue_manager_for(&queue, Some(0), &failed);
        assert_eq!(manager.previous_manual(), None);

        let mut manager = queue_manager_for(&queue, Some(2), &failed);
        assert_eq!(manager.previous_manual(), Some(0));

        let mut manager = queue_manager_for(&queue, Some(0), &failed);
        assert_eq!(manager.on_natural_end(false), QueueAction::Play(2));

        let mut manager = queue_manager_for(&queue, Some(1), &failed);
        assert_eq!(manager.on_failed(1), QueueAction::Play(2));

        let all_failed = queue.iter().map(|entry| entry.queue_entry_id).collect();
        let mut manager = queue_manager_for(&queue, Some(0), &all_failed);
        // A failed end row still lets a music queue ask for a radio refill;
        // a podcast queue simply finishes.
        assert_eq!(manager.on_natural_end(false), QueueAction::Radio);
        assert_eq!(manager.on_natural_end(true), QueueAction::Finished);
    }

    #[test]
    fn previous_on_selected_row_when_nothing_plays_does_not_jump_to_row_zero() {
        let queue = vec![entry(0), entry(1), entry(2), entry(3)];
        let failed = HashSet::new();
        assert_eq!(previous_queue_target(&queue, 3, 0.0, 3.0, &failed), Some(3));
        assert_eq!(previous_queue_target(&queue, 3, 9.0, 3.0, &failed), Some(2));
    }

    #[test]
    fn previous_skips_failed_rows_and_never_restarts_a_failed_current_row() {
        let queue = vec![entry(0), entry(1), entry(2)];
        let failed = HashSet::from([queue[2].queue_entry_id]);
        assert_eq!(previous_queue_target(&queue, 2, 0.0, 3.0, &failed), Some(1));

        let all_failed = queue.iter().map(|entry| entry.queue_entry_id).collect();
        assert_eq!(previous_queue_target(&queue, 0, 0.0, 3.0, &all_failed), None);
        assert_eq!(previous_queue_target(&queue, 2, 0.0, 3.0, &all_failed), None);
        assert_eq!(previous_queue_target(&queue, 5, 0.0, 3.0, &all_failed), None);
    }
}

fn is_podcast_track(track: &UnifiedTrack) -> bool {
    matches!(
        &track.target,
        PlaybackTarget::Native(PlaybackSource::RemoteStream { provider_id, .. })
            if provider_id.as_str() == "podcast"
    )
}

/// Replace the queue with an album or playlist and start its first track.
/// This is the one-tap collection action; the radio filler keeps the queue
/// going after the last row.
fn play_queue_from_tracks(
    ui: &MainWindow,
    player: &Arc<AudioPlayer>,
    db: &Arc<Mutex<LibraryDatabase>>,
    tracks: Vec<UnifiedTrack>,
    active_session_token: &Arc<Mutex<Option<Uuid>>>,
    active_entry: &Arc<Mutex<Option<Uuid>>>,
) -> bool {
    play_queue_from_tracks_at(
        ui,
        player,
        db,
        tracks,
        0,
        active_session_token,
        active_entry,
    )
}

/// Replace the queue with `tracks` and start the row at `start_index`.
/// Podcasts pass the tapped episode so the show replaces whatever was playing
/// and continues in feed order, while albums start at their first track.
fn play_queue_from_tracks_at(
    ui: &MainWindow,
    player: &Arc<AudioPlayer>,
    db: &Arc<Mutex<LibraryDatabase>>,
    mut tracks: Vec<UnifiedTrack>,
    start_index: usize,
    active_session_token: &Arc<Mutex<Option<Uuid>>>,
    active_entry: &Arc<Mutex<Option<Uuid>>>,
) -> bool {
    if tracks.is_empty() {
        ui.set_player_state_label("This collection has no playable tracks".into());
        return false;
    }
    // Old playlists can still contain rows from catalogues the app no longer
    // plays. Drop them before replacing the queue; otherwise the current song
    // stops and the new queue dead-ends on the removed row.
    let selected_track_id = tracks.get(start_index).map(|track| track.id);
    tracks.retain(|track| !is_removed_catalogue(&track.source));
    if tracks.is_empty() {
        ui.set_player_state_label("This collection has no playable tracks".into());
        return false;
    }
    let start_index = selected_track_id
        .and_then(|track_id| tracks.iter().position(|track| track.id == track_id))
        .unwrap_or_else(|| start_index.min(tracks.len() - 1));
    // Claim playback before the queue write, so an in-flight radio or album
    // fetch cannot start a different track while this collection is loading.
    bump_playback_intent();
    let track_ids = tracks.iter().map(|track| track.id).collect::<Vec<_>>();
    let Some(plan) = plan_queue_replacement(&track_ids, start_index) else {
        ui.set_player_state_label("This collection has no playable tracks".into());
        return false;
    };
    let start_index = plan.start_position;
    let first = plan
        .start_track_id()
        .and_then(|track_id| tracks.iter().find(|track| track.id == track_id))
        .cloned()
        .unwrap_or_else(|| tracks[start_index].clone());
    let tracks_by_id = tracks
        .iter()
        .map(|track| (track.id, track.clone()))
        .collect::<HashMap<_, _>>();
    let (entries, first_entry) = {
        let db_lock = db.lock().unwrap();
        let mut entries = Vec::new();
        let mut first_entry = None;
        // Iterate the tested plan order rather than an unrelated copy of the
        // collection. A queue replacement must preserve this exact order.
        for (position, track_id) in plan.order.iter().enumerate() {
            let Some(track) = tracks_by_id.get(track_id) else {
                continue;
            };
            if db_lock.upsert_unified_track(track).is_err() {
                continue;
            }
            let entry = QueueEntry {
                queue_entry_id: Uuid::new_v4(),
                track_id: track.id,
                position: position as i32,
            };
            if position == start_index {
                first_entry = Some(entry.clone());
            }
            entries.push(entry);
        }
        let Some(first_entry) = first_entry else {
            ui.set_player_state_label("Could not save this collection to the queue".into());
            return false;
        };
        if db_lock.save_queue(&entries).is_err() {
            ui.set_player_state_label("Could not load this collection".into());
            return false;
        }
        (entries, first_entry)
    };
    if let Some(token) = active_session_token.lock().unwrap().take() {
        player.stop(token);
    }
    *active_entry.lock().unwrap() = None;
    refresh_queue_list(ui, db);
    let start_position = entries.iter()
        .position(|entry| entry.queue_entry_id == first_entry.queue_entry_id)
        .unwrap_or(0) as i32;
    ui.set_selected_queue_index(start_position);
    ui.set_playing_queue_index(-1);
    ui.set_player_state_label("Loading".into());
    play_track_now(
        ui,
        player,
        db,
        first,
        first_entry.queue_entry_id,
        Uuid::new_v4(),
        active_session_token,
        active_entry,
    );
    true
}

/// Catalogues Raptor Music no longer plays. A play attempt explains that
/// in-app instead of opening their websites.
fn is_removed_catalogue(source: &AudioSourceKind) -> bool {
    matches!(
        source,
        AudioSourceKind::AppleMusic
            | AudioSourceKind::Jamendo
            | AudioSourceKind::MusicBrainz
            | AudioSourceKind::Tidal
    )
}

/// Resolve and start one track. The transport button and the song menu both
/// use this path so "Play now" means the same thing everywhere.
///
/// YouTube and Bandcamp audio are played by the native CPAL player (yt-dlp
/// fetches the stream), with no separate player window. Spotify metadata is
/// matched to YouTube audio; when no match exists, the player says so instead
/// of opening Spotify.
fn play_track_now(
    ui: &MainWindow,
    player: &Arc<AudioPlayer>,
    db: &Arc<Mutex<LibraryDatabase>>,
    track: UnifiedTrack,
    queue_entry_id: Uuid,
    session_token: Uuid,
    active_session_token: &Arc<Mutex<Option<Uuid>>>,
    active_entry: &Arc<Mutex<Option<Uuid>>>,
) {
    // A second press on the row that is already resolving must not queue a
    // duplicate Play behind the first one. That duplicate used to restart the
    // download and make the same song appear to load for twice as long. The
    // audio worker can accept Pause while its loader is resolving, so treat
    // that second press as a pause instead of an unexplained no-op.
    if matches!(player.get_state(), PlayerState::Loading)
        && *active_entry.lock().unwrap() == Some(queue_entry_id)
    {
        if let Some(token) = *active_session_token.lock().unwrap() {
            player.pause(token);
            // Play again must resume this load, not resolve the queue row a
            // second time. With no selected queue row, `selection_changed`
            // stays false and the Paused branch in on_play_clicked runs.
            ui.set_selected_queue_index(-1);
            ui.set_player_state_label("Paused while loading, press Play to resume".into());
        } else {
            ui.set_player_state_label("Still loading this track".into());
        }
        return;
    }
    bump_playback_intent();
    let engine_track = unified_track_to_legacy_track(track.clone());
    let target_source = engine_track.source;
    let target_id = track.id;

    // A new tap owns the player from the first moment. Stop the previous
    // session before a Spotify match, embedded player, or unavailable result
    // can return early; otherwise the old song keeps playing while the UI
    // reports that the new one could not start. Sending Stop before Play also
    // keeps the audio worker's command order deterministic.
    let previous_session = active_session_token.lock().unwrap().replace(session_token);
    if let Some(previous_session) = previous_session {
        player.stop(previous_session);
    }
    *active_entry.lock().unwrap() = Some(queue_entry_id);
    ui.set_selected_track_index(-1);
    ui.set_selected_online_track_index(-1);
    refresh_queue_list(ui, db);
    ui.set_player_state_label("Loading".into());

    // Old library rows and playlists may still carry a removed catalogue.
    // Refuse them here instead of falling through to a developer-token error
    // or an external page after the provider UI has been removed.
    if is_removed_catalogue(&track.source) {
        *active_session_token.lock().unwrap() = None;
        *active_entry.lock().unwrap() = None;
        ui.set_playing_queue_index(-1);
        ui.set_player_state_label(
            "Apple Music, Jamendo, MusicBrainz and TIDAL are no longer playable in Raptor Music".into(),
        );
        return;
    }

    // A Spotify result is metadata only. Match it to YouTube audio in the
    // local player; the Spotify page URL is used only as a search hint.
    if track.source == AudioSourceKind::Spotify {
        if let PlaybackSource::Unknown { raw_type } = &target_source {
            if let Some(url) = raw_type.strip_prefix("external-handoff:") {
                if url.starts_with("https://open.spotify.com/track/") {
                    play_spotify_track_with_youtube_audio(
                        player,
                        ui.as_weak(),
                        track.title.clone(),
                        track.artists.join(", "),
                        url.to_owned(),
                        target_id,
                        queue_entry_id,
                        session_token,
                        Arc::clone(active_session_token),
                        Arc::clone(active_entry),
                    );
                    return;
                }
            }
        }
    }

    // Nothing opens an external music site. A result that has no native or
    // embedded audio says so here, so every tap either plays in Raptor Music
    // or explains why it cannot instead of leaving the app unexpectedly.
    if let PlaybackSource::Unknown { .. } = &target_source {
        *active_session_token.lock().unwrap() = None;
        *active_entry.lock().unwrap() = None;
        ui.set_playing_queue_index(-1);
        ui.set_player_state_label("This result has no audio that Raptor Music can play".into());
        return;
    }

    if let Err(error) = player.play(target_source, target_id, queue_entry_id, session_token) {
        eprintln!("Playback error: {}", error);
        *active_session_token.lock().unwrap() = None;
        *active_entry.lock().unwrap() = None;
        ui.set_playing_queue_index(-1);
        ui.set_player_state_label(format!("Playback failed: {}", short_error(&error)).into());
    }
}

fn active_session_matches(active: Option<Uuid>, session_token: Uuid) -> bool {
    active == Some(session_token)
}

/// Plays a Spotify metadata result natively through YouTube when a match
/// can be found. The lookup runs on a worker thread so the UI never waits
/// on it, and nothing is opened outside Raptor Music: when no match exists
/// the player explains that instead of launching a browser.
/// Nothing here sends listening data anywhere: the lookup is one search
/// for the track's own title, and playback stays in the local player.
fn play_spotify_track_with_youtube_audio(
    player: &Arc<AudioPlayer>,
    ui_weak: slint::Weak<MainWindow>,
    title: String,
    artists: String,
    _handoff_url: String,
    track_id: Uuid,
    queue_entry_id: Uuid,
    session_token: Uuid,
    active_session_token: Arc<Mutex<Option<Uuid>>>,
    active_entry: Arc<Mutex<Option<Uuid>>>,
) {
    let player = Arc::clone(player);
    let artist_list: Vec<String> = if artists.trim().is_empty() {
        Vec::new()
    } else {
        artists.split(',').map(|item| item.trim().to_string()).filter(|item| !item.is_empty()).collect()
    };
    let ui_for_status = ui_weak.clone();
    let _ = slint::invoke_from_event_loop(move || {
        if let Some(ui) = ui_for_status.upgrade() {
            ui.set_player_state_label("Finding audio on YouTube".into());
        }
    });
    std::thread::spawn(move || {
        // Verify the YouTube result against the track's title and artists
        // instead of trusting the first search hit, which may be a cover or an
        // unrelated upload.
        let found = YouTubeAdapter::search_best_matching_video(&title, &artist_list);
        let (play_result, failure) = match found {
            Ok(Some(video_id)) => {
                // Hold the active-session lock across the check and the Play
                // command. A tap on another row takes the same lock, so it
                // either wins before this check (and this stale lookup exits)
                // or its Stop/Play commands are queued after this one. Without
                // that ordering, a slow Spotify lookup could start audio after
                // a newer song was already chosen.
                let active = active_session_token.lock().unwrap();
                if !active_session_matches(*active, session_token) {
                    return;
                }
                let result = player.play(
                    PlaybackSource::RemoteStream {
                        provider_id: "youtube".into(),
                        provider_track_id: video_id,
                    },
                    track_id,
                    queue_entry_id,
                    session_token,
                );
                (result.is_ok(), None)
            }
            Ok(None) => (false, None),
            Err(error) => (false, Some(error.to_string())),
        };
        if !play_result {
            let still_current = {
                let mut active = active_session_token.lock().unwrap();
                if active_session_matches(*active, session_token) {
                    *active = None;
                    true
                } else {
                    false
                }
            };
            if !still_current {
                return;
            }
            *active_entry.lock().unwrap() = None;
            let label = match failure {
                Some(error) if error.contains("yt-dlp is not installed") => {
                    "Could not resolve audio: yt-dlp is not installed (it ships with Raptor OS, update the image).".to_string()
                }
                Some(error) if error.contains("ffmpeg") => {
                    "Could not resolve audio: ffmpeg is missing or yt-dlp needs it to remux this stream.".to_string()
                }
                Some(error) if error.contains("Node") || error.contains("node") || error.contains("js-runtime") || error.contains("ejs") => {
                    "Could not resolve audio: yt-dlp needs a JavaScript runtime (Node.js) for YouTube.".to_string()
                }
                Some(error) => format!("Could not find a matching audio stream for this track: {}", short_error(&error)),
                None => "No matching audio found on YouTube for this track; try a YouTube or SoundCloud result.".to_string(),
            };
            let _ = slint::invoke_from_event_loop(move || {
                if let Some(ui) = ui_weak.upgrade() {
                    ui.set_player_state_label(label.into());
                    ui.set_playing_queue_index(-1);
                }
            });
        }
    });
}

fn unified_track_to_legacy_track(track: UnifiedTrack) -> Track {
    let source = match track.target {
        PlaybackTarget::Native(source) => source,
        PlaybackTarget::EmbeddedPlayer { provider_id, content_id } => PlaybackSource::RemoteStream {
            provider_id,
            // Old Bandcamp rows carried an embedded-player URL here; newer
            // rows never use this branch. The local player validates either.
            provider_track_id: content_id,
        },
        PlaybackTarget::ExternalHandoff { url } => PlaybackSource::Unknown {
            raw_type: format!("external-handoff:{url}"),
        },
        PlaybackTarget::Unavailable => PlaybackSource::Unknown {
            raw_type: "unavailable".into(),
        },
    };
    Track {
        id: track.id,
        title: track.title,
        artist: track.artists.join(", "),
        album: track.album,
        duration_secs: track.duration_secs,
        source,
    }
}

/// Spotify metadata search needs no account and no developer app: the
/// adapter mints the same anonymous token the official web player uses for
/// a logged-out visitor and reads its public search.
#[allow(dead_code)]
fn search_spotify_tracks(query: &str) -> Result<Vec<UnifiedTrack>, String> {
    provider_runtime()
        .load_page(0, query, SearchSort::Relevant, 0, None)
        .map(|page| page.tracks)
}

/// YouTube search needs no API key: the adapter asks yt-dlp for the same
/// public search results a browser would see.
fn search_youtube_tracks(query: &str) -> Result<Vec<UnifiedTrack>, String> {
    provider_runtime()
        .load_page(2, query, SearchSort::Relevant, 0, None)
        .map(|page| page.tracks)
}

#[allow(dead_code)]
fn search_bandcamp_tracks(query: &str) -> Result<Vec<UnifiedTrack>, String> {
    provider_runtime()
        .load_page(4, query, SearchSort::Relevant, 0, None)
        .map(|page| page.tracks)
}

/// SoundCloud search needs no account: the adapter reads the public client
/// id out of SoundCloud's own web player and uses its public search API.
#[allow(dead_code)]
fn search_soundcloud_tracks(query: &str) -> Result<Vec<UnifiedTrack>, String> {
    provider_runtime()
        .load_page(1, query, SearchSort::Relevant, 0, None)
        .map(|page| page.tracks)
}

/// Build a radio queue from a seed track. Audius seeds use Audius related
/// tracks first. YouTube is the primary general source because every result
/// is playable in the native player; Audius search is the fallback when
/// YouTube returns nothing. Tracks already in the library are skipped, so a
/// long session keeps discovering new rows. If the catalogue is exhausted, a
/// final small pass allows repeats instead of stopping, matching the endless
/// radio behaviour of a streaming service.
fn radio_tracks_for_seed(seed: &UnifiedTrack, db: &Arc<Mutex<LibraryDatabase>>) -> Vec<UnifiedTrack> {
    let existing = db.lock().unwrap().get_all_unified_tracks().unwrap_or_default()
        .into_iter()
        .map(|track| track.id)
        .collect::<HashSet<_>>();
    let artist = seed.artists.first().cloned().unwrap_or_default();
    let mut queries = Vec::new();
    if !artist.is_empty() {
        queries.push(format!("{artist} radio"));
        queries.push(artist.clone());
    }
    queries.push(seed.title.clone());
    let mut seen = existing;
    seen.insert(seed.id);
    let mut result = Vec::new();
    if seed.source == AudioSourceKind::Audius {
        if let Ok(related) = provider_runtime().related_tracks(seed, 10) {
            for candidate in related {
                if !seen.insert(candidate.id) {
                    continue;
                }
                result.push(candidate);
                if result.len() >= 10 {
                    return result;
                }
            }
        }
    }
    for query in &queries {
        let candidates = match search_youtube_tracks(query) {
            Ok(tracks) if !tracks.is_empty() => tracks,
            _ => search_audius_tracks(query, "relevant").unwrap_or_default(),
        };
        for candidate in candidates {
            if !seen.insert(candidate.id) {
                continue;
            }
            result.push(candidate);
            if result.len() >= 10 {
                return result;
            }
        }
    }
    if result.is_empty() {
        // Small or fully cached catalogues still need a next track; repeat
        // the best matches rather than letting autoplay stop.
        let candidates = match search_youtube_tracks(&queries[0]) {
            Ok(tracks) => tracks,
            Err(_) => Vec::new(),
        };
        result.extend(candidates.into_iter().filter(|candidate| candidate.id != seed.id).take(6));
    }
    result
}

/// Public iTunes podcast search. No account or API key is involved; the
/// results carry the RSS feed URL that `fetch_podcast_episodes` reads.
fn search_podcast_shows(query: &str) -> Result<Vec<PodcastShow>, String> {
    let query = query.trim();
    if query.is_empty() {
        return Ok(Vec::new());
    }
    let client = raptor_audio::public_http_client_builder()
        .user_agent("RaptorMusic/0.2.24")
        .connect_timeout(Duration::from_secs(8))
        .timeout(Duration::from_secs(20))
        .build()
        .map_err(|error| format!("Could not initialize podcast search: {error}"))?;
    let response = client
        .get("https://itunes.apple.com/search")
        .query(&[
            ("term", query),
            ("media", "podcast"),
            ("entity", "podcast"),
            ("limit", "12"),
        ])
        .send()
        .and_then(|response| response.error_for_status())
        .map_err(|error| format!("Podcast search is unavailable: {error}"))?;
    let payload: serde_json::Value = response
        .json()
        .map_err(|error| format!("Podcast search returned unreadable data: {error}"))?;
    Ok(parse_itunes_search(&payload))
}

/// Fetches a podcast RSS feed and converts its episodes into playable local
/// tracks. The enclosure is buffered by the local player like every other
/// online source; nothing here opens a browser or a provider player window.
fn is_public_podcast_feed_url(url: &reqwest::Url) -> bool {
    raptor_core::net::is_public_https_url(url.as_str(), &[])
}

fn charset_from_content_type(value: &str) -> Option<String> {
    value.split(';').find_map(|part| {
        let (name, value) = part.split_once('=')?;
        name.trim().eq_ignore_ascii_case("charset").then(|| {
            value
                .trim()
                .trim_matches('"')
                .trim_matches('\'')
                .to_string()
        })
    })
}

fn charset_from_xml_declaration(bytes: &[u8]) -> Option<String> {
    let head = String::from_utf8_lossy(&bytes[..bytes.len().min(512)]);
    let lower = head.to_ascii_lowercase();
    let start = lower.find("encoding")?;
    let rest = &head[start..];
    let equals = rest.find('=')?;
    let quote = rest[equals + 1..].chars().next()?;
    if quote != '"' && quote != '\'' {
        return None;
    }
    let value_start = equals + 1 + quote.len_utf8();
    let end = rest[value_start..].find(quote)?;
    let value = rest[value_start..value_start + end].trim();
    (!value.is_empty()).then(|| value.to_string())
}

/// Decode the feed using the charset from its Content-Type header, then the
/// XML declaration. Podcast hosting is not uniformly UTF-8, and a strict
/// string read used to reject a valid ISO-8859-1 feed before the parser saw
/// it.
fn decode_feed_body(bytes: &[u8], content_type: Option<&str>) -> String {
    let charset = content_type
        .and_then(charset_from_content_type)
        .or_else(|| charset_from_xml_declaration(bytes));
    let encoding = charset
        .as_deref()
        .and_then(|label| encoding_rs::Encoding::for_label(label.as_bytes()))
        .unwrap_or(encoding_rs::UTF_8);
    let (text, _, _) = encoding.decode(bytes);
    text.into_owned()
}

fn fetch_podcast_episodes(show: &PodcastShow) -> Result<Vec<UnifiedTrack>, String> {
    const MAX_FEED_BYTES: u64 = 8 * 1024 * 1024;
    let feed_url = reqwest::Url::parse(&show.feed_url)
        .map_err(|_| "The podcast feed URL is invalid".to_string())?;
    if !is_public_podcast_feed_url(&feed_url) {
        return Err("The podcast feed must use a public HTTPS URL".into());
    }
    let client = raptor_audio::public_http_client_builder()
        .user_agent("RaptorMusic/0.2.24")
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(30))
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 5 {
                attempt.error("too many podcast feed redirects")
            } else if is_public_podcast_feed_url(attempt.url()) {
                attempt.follow()
            } else {
                attempt.error("the podcast feed redirected to an unsafe address")
            }
        }))
        .build()
        .map_err(|error| format!("Could not initialize podcast feed request: {error}"))?;
    let mut response = client
        .get(feed_url)
        .send()
        .and_then(|response| response.error_for_status())
        .map_err(|error| format!("Could not load {}: {error}", show.title))?;
    let final_url = response.url().clone();
    if !is_public_podcast_feed_url(&final_url) {
        return Err("The podcast feed redirected to an insecure or private address".into());
    }
    if response.content_length().is_some_and(|length| length > MAX_FEED_BYTES) {
        return Err("This podcast feed is larger than Raptor Music's 8 MiB limit".into());
    }
    let content_type = response
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .map(str::to_owned);
    let mut body_bytes = Vec::new();
    response
        .by_ref()
        .take(MAX_FEED_BYTES + 1)
        .read_to_end(&mut body_bytes)
        .map_err(|error| format!("Could not read the podcast feed: {error}"))?;
    if body_bytes.len() as u64 > MAX_FEED_BYTES {
        return Err("This podcast feed is larger than Raptor Music's 8 MiB limit".into());
    }
    let body = decode_feed_body(&body_bytes, content_type.as_deref());
    let episodes = parse_feed(&body);
    if episodes.is_empty() {
        return Err("This podcast feed has no playable episodes".into());
    }
    let tracks = episodes
        .into_iter()
        .map(|episode| {
            UnifiedTrack::from_provider(
                ProviderTrackRecord {
                    source: AudioSourceKind::Other,
                    source_track_id: format!("podcast:{}:{}", show.id, episode.audio_url),
                    title: episode.title,
                    artists: vec![show.title.clone()],
                    album: Some(show.title.clone()),
                    artwork_url: show.artwork_url.clone(),
                    duration_secs: episode.duration_secs,
                    isrc: None,
                },
                PlaybackAccess::DirectStream,
                PlaybackTarget::Native(PlaybackSource::RemoteStream {
                    provider_id: "podcast".into(),
                    provider_track_id: episode.audio_url,
                }),
            )
        })
        .collect::<Vec<_>>();
    Ok(tracks)
}

const RECENT_TRACK_LIMIT: usize = 30;
const RECENT_PLAYLIST_LIMIT: usize = 8;

fn recent_playlist_ids(db: &LibraryDatabase) -> Vec<Uuid> {
    db.get_state_value("recent_playlist_ids").ok().flatten()
        .and_then(|raw| serde_json::from_str::<Vec<String>>(&raw).ok())
        .map(|ids| ids.iter().filter_map(|id| Uuid::parse_str(id).ok()).collect())
        .unwrap_or_default()
}

fn remember_recent_playlist(db: &LibraryDatabase, playlist_id: Uuid) {
    let mut ids = recent_playlist_ids(db);
    ids.retain(|id| *id != playlist_id);
    ids.insert(0, playlist_id);
    ids.truncate(RECENT_PLAYLIST_LIMIT);
    if let Ok(encoded) = serde_json::to_string(
        &ids.iter().map(|id| id.to_string()).collect::<Vec<_>>()
    ) {
        let _ = db.set_state_value("recent_playlist_ids", &encoded);
    }
}

fn recent_playlists(db: &Arc<Mutex<LibraryDatabase>>) -> Vec<Playlist> {
    let db_lock = db.lock().unwrap();
    let playlists = db_lock.get_playlists().unwrap_or_default();
    recent_playlist_ids(&db_lock).into_iter()
        .filter_map(|id| playlists.iter().find(|playlist| playlist.id == id).cloned())
        .collect()
}

const RECENT_SEARCH_LIMIT: usize = 8;

/// The last few settled queries, newest first, kept in the existing key/value
/// store so the Search view can offer them again after a restart.
fn recent_searches(db: &LibraryDatabase) -> Vec<String> {
    db.get_state_value("recent_searches").ok().flatten()
        .and_then(|raw| serde_json::from_str::<Vec<String>>(&raw).ok())
        .unwrap_or_default()
}

fn remember_recent_search(db: &LibraryDatabase, query: &str) {
    let query = query.trim();
    if query.chars().count() <= 1 {
        return;
    }
    let mut searches = recent_searches(db);
    searches.retain(|entry| !entry.eq_ignore_ascii_case(query));
    searches.insert(0, query.to_string());
    searches.truncate(RECENT_SEARCH_LIMIT);
    if let Ok(encoded) = serde_json::to_string(&searches) {
        let _ = db.set_state_value("recent_searches", &encoded);
    }
}

fn refresh_recent_search_list(ui: &MainWindow, db: &Arc<Mutex<LibraryDatabase>>) {
    let searches = db.lock()
        .map(|db_lock| recent_searches(&db_lock))
        .unwrap_or_default();
    ui.set_recent_search_list(slint::ModelRc::new(slint::VecModel::from(
        searches.into_iter().map(Into::into).collect::<Vec<slint::SharedString>>(),
    )));
}

fn recent_track_ids(db: &LibraryDatabase) -> Vec<Uuid> {
    db.get_state_value("recent_track_ids").ok().flatten()
        .and_then(|raw| serde_json::from_str::<Vec<String>>(&raw).ok())
        .map(|ids| ids.iter().filter_map(|id| Uuid::parse_str(id).ok()).collect())
        .unwrap_or_default()
}

/// Keep a small, ordered listening history in the existing key/value store so
/// the home screen can show recently played music without a schema change.
fn remember_recent_track(db: &LibraryDatabase, track_id: Uuid) {
    let mut ids = recent_track_ids(db);
    ids.retain(|id| *id != track_id);
    ids.insert(0, track_id);
    ids.truncate(RECENT_TRACK_LIMIT);
    let encoded = serde_json::to_string(
        &ids.iter().map(|id| id.to_string()).collect::<Vec<_>>()
    );
    if let Ok(encoded) = encoded {
        let _ = db.set_state_value("recent_track_ids", &encoded);
    }
}

/// A recent album is derived from listening history: the last few distinct
/// album names the listener played, with the cover of the first track seen.
/// Nothing is invented; an album only appears when the user actually played
/// a track that carries an album tag.
#[derive(Clone, Debug)]
struct HomeAlbum {
    title: String,
    artist: String,
    artwork_url: Option<String>,
}

fn home_recent_albums(db: &Arc<Mutex<LibraryDatabase>>) -> Vec<HomeAlbum> {
    let db_lock = db.lock().unwrap();
    let all_tracks = db_lock.get_all_unified_tracks().unwrap_or_default();
    let mut seen = HashSet::new();
    let mut albums = Vec::new();
    for id in recent_track_ids(&db_lock) {
        let Some(track) = all_tracks.iter().find(|track| track.id == id) else { continue };
        let Some(album) = track.album.as_deref().map(str::trim).filter(|album| !album.is_empty()) else {
            continue;
        };
        let artist = track.artists.first().cloned().unwrap_or_default();
        let key = (album.to_lowercase(), artist.to_lowercase());
        if !seen.insert(key) {
            continue;
        }
        albums.push(HomeAlbum {
            title: album.to_string(),
            artist,
            artwork_url: track.artwork_url.clone(),
        });
        if albums.len() >= 6 {
            break;
        }
    }
    albums
}

fn recent_album_rows(albums: &[HomeAlbum]) -> Vec<TrackData> {
    albums.iter().map(|album| TrackData {
        id: format!("album:{}:{}", album.artist, album.title).into(),
        title: album.title.clone().into(),
        artist: album.artist.clone().into(),
        album: "Album".into(),
        duration: "Play".into(),
        has_cover: artwork_url_has_cover(album.artwork_url.as_deref()),
        initial: track_initial(&album.title).into(),
        cover: load_track_artwork(album.artwork_url.as_deref()),
    }).collect()
}

/// Every saved track that is not a local file: results the listener kept from
/// a service, imported profile tracks, and whole imported playlists. They are
/// shown beside local music in the library rather than in a separate app.
fn saved_online_tracks(db: &Arc<Mutex<LibraryDatabase>>) -> Vec<UnifiedTrack> {
    let db_lock = db.lock().unwrap();
    db_lock.get_all_unified_tracks().unwrap_or_default()
        .into_iter()
        .filter(|track| !is_local_unified(track))
        .collect()
}

fn home_recent_tracks(db: &Arc<Mutex<LibraryDatabase>>) -> Vec<UnifiedTrack> {
    let db_lock = db.lock().unwrap();
    let all_tracks = db_lock.get_all_unified_tracks().unwrap_or_default();
    let mut recent = recent_track_ids(&db_lock).into_iter()
        .filter_map(|id| all_tracks.iter().find(|track| track.id == id).cloned())
        .collect::<Vec<_>>();
    // The shelf shows a handful of rows; keep the stored history longer so
    // it can grow a full history view later without loading 30 covers here.
    recent.truncate(8);
    recent
}

/// Recommend tracks from the artists the listener already plays, then fill
/// the shelf with the rest of the library so a new install still has a start.
fn home_recommended_tracks(db: &Arc<Mutex<LibraryDatabase>>) -> Vec<UnifiedTrack> {
    let db_lock = db.lock().unwrap();
    let all_tracks = db_lock.get_all_unified_tracks().unwrap_or_default();
    let recent_ids = recent_track_ids(&db_lock);
    let recent_artists = recent_ids.iter()
        .filter_map(|id| all_tracks.iter().find(|track| track.id == *id))
        .flat_map(|track| track.artists.iter().map(|artist| artist.to_lowercase()))
        .collect::<HashSet<_>>();

    let mut recommended = Vec::new();
    let mut seen = HashSet::new();
    for track in &all_tracks {
        if recent_ids.contains(&track.id) {
            continue;
        }
        if track.artists.iter().any(|artist| recent_artists.contains(&artist.to_lowercase()))
            && seen.insert(track.id) {
            recommended.push(track.clone());
        }
    }
    for track in &all_tracks {
        if recommended.len() >= 12 {
            break;
        }
        if recent_ids.contains(&track.id) || !seen.insert(track.id) {
            continue;
        }
        recommended.push(track.clone());
    }
    recommended.truncate(12);
    recommended
}

fn refresh_home_sections(ui: &MainWindow, db: &Arc<Mutex<LibraryDatabase>>) {
    refresh_home_sections_inner(ui, db, true);
}

fn refresh_home_sections_inner(ui: &MainWindow, db: &Arc<Mutex<LibraryDatabase>>, prefetch: bool) {
    let recent = home_recent_tracks(db);
    let recommended = home_recommended_tracks(db);
    let albums = home_recent_albums(db);
    let saved = saved_online_tracks(db);
    let recent_rows = unified_tracks_to_slint(&recent);
    let recommended_rows = unified_tracks_to_slint(&recommended);
    let album_rows = recent_album_rows(&albums);
    let saved_rows = unified_tracks_to_slint(&saved);
    let playlist_counts = db.lock().ok()
        .and_then(|db_lock| db_lock.get_playlist_track_counts().ok())
        .unwrap_or_default();
    let recent_playlist_rows = playlist_rows(recent_playlists(db), &playlist_counts);
    ui.set_recent_track_list(slint::ModelRc::new(slint::VecModel::from(recent_rows)));
    ui.set_recommended_track_list(slint::ModelRc::new(slint::VecModel::from(recommended_rows)));
    ui.set_recent_album_list(slint::ModelRc::new(slint::VecModel::from(album_rows)));
    ui.set_library_track_list(slint::ModelRc::new(slint::VecModel::from(saved_rows)));
    ui.set_recent_playlist_list(slint::ModelRc::new(slint::VecModel::from(recent_playlist_rows)));
    if !prefetch {
        return;
    }
    // Home shelves are refreshed on the UI thread. Cached covers appear at
    // once; missing ones are fetched off-thread and the shelves are rebuilt
    // from current database rows so imported playlists and recent songs get
    // real thumbnails, not only search results.
    let missing = recent.iter().chain(recommended.iter()).chain(saved.iter())
        .filter(|track| track_needs_artwork(track))
        .cloned()
        .collect::<Vec<_>>();
    let album_urls = albums.iter()
        .filter_map(|album| album.artwork_url.clone())
        .filter(|url| cached_track_artwork_path(url).is_none())
        .collect::<Vec<_>>();
    if missing.is_empty() && album_urls.is_empty() {
        return;
    }
    let ui_weak = ui.as_weak();
    let db = Arc::clone(db);
    std::thread::spawn(move || {
        prefetch_track_artwork(&missing);
        prefetch_artwork_urls(album_urls);
        // Rebuild from the database on the event loop so the newly cached
        // covers replace the letter tiles without holding up the UI thread.
        let _ = slint::invoke_from_event_loop(move || {
            if let Some(ui) = ui_weak.upgrade() {
                refresh_home_sections_inner(&ui, &db, false);
            }
        });
    });
}

fn unified_tracks_to_slint(tracks: &[UnifiedTrack]) -> Vec<TrackData> {
    tracks.iter().map(|track| {
        let duration = track.duration_secs.unwrap_or(0);
        TrackData {
            id: track.id.to_string().into(),
            title: track.title.clone().into(),
            artist: track.artists.join(", ").into(),
            album: track.album.clone().unwrap_or_default().into(),
            duration: if track.duration_secs.is_some() {
                format!("{}:{:02}", duration / 60, duration % 60).into()
            } else {
                ", ".into()
            },
            has_cover: unified_track_has_cover(track),
            initial: track_initial(&track.title).into(),
            cover: unified_track_cover(track),
        }
    }).collect()
}

fn tracks_to_slint(tracks: &[Track]) -> Vec<TrackData> {
    tracks.iter().map(|track| {
        let duration = track.duration_secs.unwrap_or(0);
        let cover = match &track.source {
            PlaybackSource::LocalFile { path } => local_cover_image(path),
            _ => slint::Image::default(),
        };
        let has_cover = matches!(&track.source, PlaybackSource::LocalFile { path }
            if local_artwork::cover_path_for_audio_file(path).is_some());
        TrackData {
            id: track.id.to_string().into(),
            title: track.title.clone().into(),
            artist: track.artist.clone().into(),
            album: track.album.clone().unwrap_or_default().into(),
            duration: format!("{}:{:02}", duration / 60, duration % 60).into(),
            has_cover,
            initial: track_initial(&track.title).into(),
            cover,
        }
    }).collect()
}

/// First letter of the most meaningful word, used for the generated fallback
/// tiles. This is never a substitute for real artwork: it only keeps a row
/// readable when a provider has no image or the image cannot be fetched.
fn track_initial(name: &str) -> String {
    name.chars()
        .find(|value| value.is_alphanumeric())
        .map(|value| value.to_uppercase().collect::<String>())
        .unwrap_or_else(|| "♫".to_string())
}

fn is_local_unified(track: &UnifiedTrack) -> bool {
    matches!(
        &track.target,
        PlaybackTarget::Native(PlaybackSource::LocalFile { .. })
    )
}

/// A safe YouTube thumbnail for a video id. The id is never interpolated
/// into a URL unless it is exactly the 11-character YouTube shape; provider
/// ids are not trusted as path segments.
fn youtube_thumbnail_url(provider_track_id: &str) -> Option<String> {
    let id = provider_track_id.trim();
    if id.len() != 11
        || !id.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
    {
        return None;
    }
    Some(format!("https://i.ytimg.com/vi/{id}/hqdefault.jpg"))
}

/// The artwork URL a row can actually use. Explicit provider artwork wins;
/// a YouTube result without a stored URL still gets the video thumbnail,
/// which is the same image YouTube search exposed.
fn unified_track_artwork_url(track: &UnifiedTrack) -> Option<String> {
    if let Some(url) = track.artwork_url.as_deref()
        .map(str::trim)
        .filter(|url| !url.is_empty())
    {
        return Some(url.to_string());
    }
    if let PlaybackTarget::Native(PlaybackSource::RemoteStream {
        provider_id,
        provider_track_id,
    }) = &track.target
    {
        if provider_id.as_str() == "youtube" {
            return youtube_thumbnail_url(provider_track_id);
        }
    }
    None
}

/// Whether the cover for this row can be drawn right now. It is cheap (a cache
/// lookup, not a decode) and is recomputed whenever a list is rebuilt after
/// artwork prefetching, so a row swaps its fallback tile for the real
/// image instead of staying blank.
fn unified_track_has_cover(track: &UnifiedTrack) -> bool {
    if let Some(url) = unified_track_artwork_url(track) {
        return cached_track_artwork_path(&url).is_some();
    }
    if let PlaybackTarget::Native(PlaybackSource::LocalFile { path }) = &track.target {
        return local_artwork::cover_path_for_audio_file(path).is_some();
    }
    false
}

fn artwork_url_has_cover(url: Option<&str>) -> bool {
    url.and_then(cached_track_artwork_path).is_some()
}

fn collection_track_rows(collections: &[AudiusCollection]) -> Vec<TrackData> {
    collections.iter().map(|item| TrackData {
        id: item.id.clone().into(),
        title: item.title.clone().into(),
        artist: format!(
            "{} · {} · {}",
            collection_provider_label(&item.provider),
            item.creator,
            item.kind
        ).into(),
        album: item.kind.clone().into(),
        duration: "Open".into(),
        has_cover: artwork_url_has_cover(item.artwork_url.as_deref()),
        initial: track_initial(&item.title).into(),
        cover: load_track_artwork(item.artwork_url.as_deref()),
    }).collect()
}

fn artist_track_rows(artists: &[AudiusArtist]) -> Vec<TrackData> {
    artists.iter().map(|artist| TrackData {
        id: artist.id.clone().into(),
        title: artist.name.clone().into(),
        artist: format!("@{}", artist.handle).into(),
        album: match artist.provider.as_str() {
            "audius" => "Audius artist profile".into(),
            "soundcloud" => "SoundCloud artist profile".into(),
            _ => "Artist in these search results".into(),
        },
        duration: "Open".into(),
        has_cover: artwork_url_has_cover(artist.artwork_url.as_deref()),
        initial: track_initial(&artist.name).into(),
        cover: load_track_artwork(artist.artwork_url.as_deref()),
    }).collect()
}

fn podcast_track_rows(podcasts: &[PodcastShow]) -> Vec<TrackData> {
    podcasts.iter().map(|show| TrackData {
        id: show.id.clone().into(),
        title: show.title.clone().into(),
        artist: format!("Podcast · {}", show.author).into(),
        album: "Podcast".into(),
        duration: "Open".into(),
        has_cover: artwork_url_has_cover(show.artwork_url.as_deref()),
        initial: track_initial(&show.title).into(),
        cover: load_track_artwork(show.artwork_url.as_deref()),
    }).collect()
}

fn is_local_track(track: &Track) -> bool {
    matches!(&track.source, PlaybackSource::LocalFile { .. })
}

fn refresh_track_list(ui: &MainWindow, db: &Arc<Mutex<LibraryDatabase>>) {
    let db_lock = db.lock().unwrap();
    let initial_tracks = db_lock.get_all_tracks().unwrap_or_default()
        .into_iter().filter(is_local_track).collect::<Vec<_>>();
    ui.set_track_list(slint::ModelRc::new(slint::VecModel::from(tracks_to_slint(&initial_tracks))));
    // Preserve the local list above and add the tracks the listener saved from
    // a service or imported from a profile. Both kinds of row are playable
    // through the same one-tap path.
    let saved = db_lock.get_all_unified_tracks().unwrap_or_default()
        .into_iter().filter(|track| !is_local_unified(track)).collect::<Vec<_>>();
    ui.set_library_track_list(slint::ModelRc::new(slint::VecModel::from(unified_tracks_to_slint(&saved))));
}

fn playlist_rows(playlists: Vec<Playlist>, counts: &HashMap<Uuid, usize>) -> Vec<PlaylistData> {
    playlists.into_iter().map(|playlist| {
        let has_cover = playlist.artwork_path.as_deref()
            .map(|path| Path::new(path).is_file())
            .unwrap_or(false);
        let cover = if has_cover {
            playlist.artwork_path.as_deref()
                .and_then(|path| slint::Image::load_from_path(Path::new(path)).ok())
                .unwrap_or_default()
        } else {
            slint::Image::default()
        };
        PlaylistData {
            id: playlist.id.to_string().into(),
            name: playlist.name.clone().into(),
            track_count: counts.get(&playlist.id).copied().unwrap_or(0) as i32,
            initial: track_initial(&playlist.name).into(),
            has_cover,
            cover,
        }
    }).collect()
}

fn refresh_playlist_list(ui: &MainWindow, db: &Arc<Mutex<LibraryDatabase>>) {
    let db_lock = db.lock().unwrap();
    let playlists = db_lock.get_playlists().unwrap_or_default();
    let counts = db_lock.get_playlist_track_counts().unwrap_or_default();
    let rows = playlist_rows(playlists, &counts);
    ui.set_playlist_list(slint::ModelRc::new(slint::VecModel::from(rows)));
}

/// Rebuild the opened playlist's rows from unified tracks so covers, provider
/// ids and playback targets survive the legacy playlist table.
fn refresh_playlist_detail(ui: &MainWindow, db: &Arc<Mutex<LibraryDatabase>>) {
    refresh_playlist_detail_inner(ui, db, true);
}

fn refresh_playlist_detail_inner(ui: &MainWindow, db: &Arc<Mutex<LibraryDatabase>>, prefetch: bool) {
    let index = ui.get_selected_playlist_index();
    if index < 0 {
        ui.set_playlist_detail_name("".into());
        ui.set_playlist_track_list(slint::ModelRc::new(slint::VecModel::from(Vec::<TrackData>::new())));
        return;
    }
    let (name, tracks, artwork_path) = {
        let db_lock = db.lock().unwrap();
        let playlists = db_lock.get_playlists().unwrap_or_default();
        let Some(playlist) = playlists.get(index as usize) else {
            return;
        };
        let ids = db_lock.get_playlist_tracks(playlist.id).unwrap_or_default()
            .into_iter().map(|track| track.id).collect::<Vec<_>>();
        let artwork_path = playlist.artwork_path.clone();
        let all = db_lock.get_all_unified_tracks().unwrap_or_default();
        // Build the lookup once; a playlist can easily hold thousands of
        // rows, and scanning the whole library per row is quadratic.
        let by_id = all.into_iter()
            .map(|track| (track.id, track))
            .collect::<HashMap<_, _>>();
        let tracks = ids.iter()
            .filter_map(|id| by_id.get(id).cloned())
            .collect::<Vec<_>>();
        (playlist.name.clone(), tracks, artwork_path)
    };
    let cover = artwork_path.as_deref()
        .and_then(|path| slint::Image::load_from_path(Path::new(path)).ok())
        .unwrap_or_default();
    ui.set_has_playlist_detail_cover(
        artwork_path.as_deref().map(|path| Path::new(path).is_file()).unwrap_or(false));
    ui.set_playlist_detail_cover(cover);
    ui.set_playlist_detail_initial(track_initial(&name).into());
    ui.set_playlist_detail_name(name.into());
    ui.set_playlist_track_list(slint::ModelRc::new(slint::VecModel::from(unified_tracks_to_slint(&tracks))));
    if !prefetch {
        return;
    }
    let missing = tracks.iter()
        .filter(|track| track_needs_artwork(track))
        .cloned()
        .collect::<Vec<_>>();
    if missing.is_empty() {
        return;
    }
    let ui_weak = ui.as_weak();
    let db = Arc::clone(db);
    std::thread::spawn(move || {
        prefetch_track_artwork(&missing);
        let _ = slint::invoke_from_event_loop(move || {
            if let Some(ui) = ui_weak.upgrade() {
                refresh_playlist_detail_inner(&ui, &db, false);
            }
        });
    });
}

fn track_artwork_cache_path(url: &str, extension: &str) -> Result<PathBuf, String> {
    let directory = music_data_dir()
        .map_err(|_| "Could not open the Raptor Music data directory".to_string())?
        .join("artwork");
    std::fs::create_dir_all(&directory)
        .map_err(|_| "Could not create the track-artwork cache".to_string())?;
    let mut hasher = Sha256::new();
    hasher.update(url.as_bytes());
    let digest = hasher.finalize();
    Ok(directory.join(format!("{digest:x}.{extension}")))
}

/// Slint picks a decoder from the file extension, so the cache keeps the real
/// image extension instead of a generic one.
fn cached_track_artwork_path(url: &str) -> Option<PathBuf> {
    for extension in ["jpg", "png", "gif", "webp"] {
        if let Ok(path) = track_artwork_cache_path(url, extension) {
            if path.exists() {
                return Some(path);
            }
        }
    }
    None
}

/// Track covers come from public provider CDNs. Keep the allowlist narrow so
/// a provider response can never turn into an arbitrary file download.
fn is_approved_track_artwork_host(host: &str) -> bool {
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    host == "i.scdn.co"
        || host.ends_with(".scdn.co")
        || host.ends_with(".spotifycdn.com")
        // Only old library rows still point at these three removed
        // providers, so their covers keep working.
        || host.ends_with(".mzstatic.com")
        || host.ends_with(".audius.co")
        || host.ends_with(".audiususercontent.com")
        || host.ends_with(".sndcdn.com")
        || host.ends_with(".ytimg.com")
        || host.ends_with(".ggpht.com")
        || host == "lh3.googleusercontent.com"
        || host.ends_with(".googleusercontent.com")
        || host.ends_with(".bcbits.com")
        || host.ends_with(".jamendo.com")
        || host.ends_with(".cloudfront.net")
        || host == "coverartarchive.org"
        || host.ends_with(".coverartarchive.org")
        || host == "archive.org"
        || host.ends_with(".archive.org")
}

fn cache_track_artwork_with_timeout(url: &str, timeout: Duration) -> Result<(), String> {
    let parsed = url::Url::parse(url)
        .map_err(|_| "Track artwork URL is invalid".to_string())?;
    if parsed.scheme() != "https" || parsed.port_or_known_default() != Some(443)
        || !parsed.username().is_empty() || parsed.password().is_some() {
        return Err("Track artwork must use a public HTTPS URL".into());
    }
    if !is_approved_track_artwork_host(parsed.host_str().unwrap_or_default()) {
        return Err("Track artwork host is not an approved provider CDN".into());
    }
    if cached_track_artwork_path(url).is_some() {
        return Ok(());
    }
    let client = raptor_audio::public_http_client_builder()
        .timeout(timeout)
        // Provider CDNs redirect between their own image hosts. Follow a
        // small number and validate the final URL below.
        .redirect(reqwest::redirect::Policy::limited(3))
        .build()
        .map_err(|_| "Could not create the track-artwork connection".to_string())?;
    let response = client.get(parsed).send()
        .map_err(|_| "Could not retrieve track artwork".to_string())?;
    if !response.status().is_success() {
        return Err("The provider did not return track artwork".into());
    }
    let final_url = response.url().clone();
    if final_url.scheme() != "https"
        || !is_approved_track_artwork_host(final_url.host_str().unwrap_or_default())
    {
        return Err("Track artwork redirected to an unapproved host".into());
    }
    if response.content_length().is_some_and(|length| length > 3 * 1024 * 1024) {
        return Err("Track artwork exceeds the 3 MiB cache limit".into());
    }
    let mut limited_response = std::io::Read::take(response, (3 * 1024 * 1024 + 1) as u64);
    let mut bytes = Vec::new();
    std::io::Read::read_to_end(&mut limited_response, &mut bytes)
        .map_err(|_| "Could not read track artwork".to_string())?;
    if bytes.len() > 3 * 1024 * 1024 {
        return Err("Track artwork exceeds the 3 MiB cache limit".into());
    }
    let extension = if bytes.starts_with(&[0xff, 0xd8, 0xff]) {
        "jpg"
    } else if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        "png"
    } else if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        "gif"
    } else if bytes.len() > 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        "webp"
    } else {
        return Err("Provider artwork did not match a supported image format".into());
    };
    let destination = track_artwork_cache_path(url, extension)?;
    let temporary = destination.with_extension(format!("{extension}.{}.tmp", Uuid::new_v4()));
    std::fs::write(&temporary, &bytes)
        .map_err(|_| "Could not cache track artwork".to_string())?;
    std::fs::rename(&temporary, &destination)
        .map_err(|_| "Could not finalize the track-artwork cache".to_string())?;
    Ok(())
}

fn local_cover_image(path: &Path) -> slint::Image {
    local_artwork::cover_path_for_audio_file(path)
        .and_then(|cover| slint::Image::load_from_path(&cover).ok())
        .unwrap_or_default()
}

/// A unified row's cover comes from its provider URL, or from the local file
/// itself when the row is a local track. Local files never make a network
/// request for artwork.
fn unified_track_cover(track: &UnifiedTrack) -> slint::Image {
    if let Some(url) = unified_track_artwork_url(track) {
        return load_track_artwork(Some(&url));
    }
    if let PlaybackTarget::Native(PlaybackSource::LocalFile { path }) = &track.target {
        return local_cover_image(path);
    }
    slint::Image::default()
}

fn load_track_artwork(url: Option<&str>) -> slint::Image {
    if let Some(url) = url {
        if let Some(path) = cached_track_artwork_path(url) {
            if let Ok(image) = slint::Image::load_from_path(&path) {
                return image;
            }
        }
    }
    slint::Image::default()
}

fn track_needs_artwork(track: &UnifiedTrack) -> bool {
    unified_track_artwork_url(track)
        .is_some_and(|url| cached_track_artwork_path(&url).is_none())
}

/// Download missing covers in parallel. Search runs on a worker thread, so
/// this never blocks the UI. Already-cached images are skipped.
fn prefetch_track_artwork(tracks: &[UnifiedTrack]) {
    let urls = tracks.iter()
        .filter_map(unified_track_artwork_url)
        .collect();
    prefetch_artwork_urls(urls);
}

fn prefetch_artwork_urls(urls: Vec<String>) {
    let _ = prefetch_artwork_urls_until(urls, None);
}

/// Download covers in parallel. With a deadline, workers stop taking new URLs
/// once it passes and the untouched ones are returned so a caller can finish
/// them in the background.
fn prefetch_artwork_urls_until(urls: Vec<String>, deadline: Option<Instant>) -> Vec<String> {
    if urls.is_empty() {
        return Vec::new();
    }
    let mut urls = urls;
    urls.sort();
    urls.dedup();
    // Fetch in display order (FIFO). The old pop() took the last URL first,
    // so the top result's cover arrived last and rows looked blank for longest.
    let queue = Arc::new(Mutex::new(VecDeque::from(urls)));
    let mut handles = Vec::new();
    for _ in 0..4 {
        let queue = Arc::clone(&queue);
        handles.push(std::thread::spawn(move || {
            loop {
                if deadline.is_some_and(|at| Instant::now() >= at) {
                    break;
                }
                let url = { queue.lock().unwrap().pop_front() };
                let Some(url) = url else { break; };
                // Prefetch is best effort: a slow CDN must not pin a worker
                // (or a result list waiting on one) for the full request timeout.
                let _ = cache_track_artwork_with_timeout(&url, Duration::from_secs(2));
            }
        }));
    }
    for handle in handles {
        let _ = handle.join();
    }
    Arc::try_unwrap(queue)
        .map(|queue| queue.into_inner().unwrap().into_iter().collect())
        .unwrap_or_default()
}

fn profile_avatar_cache_path(profile_id: Uuid, extension: &str) -> Result<PathBuf, String> {
    let directory = music_data_dir().map_err(|_| "Could not open the Raptor Music data directory".to_string())?
        .join("avatars");
    std::fs::create_dir_all(&directory)
        .map_err(|_| "Could not create the profile-avatar cache".to_string())?;
    Ok(directory.join(format!("{profile_id}.{extension}")))
}

/// Downloads only public profile artwork from known provider CDNs.
/// Redirects, non-image responses, unexpected hosts and oversized files are rejected.
fn is_approved_profile_artwork_host(host: &str) -> bool {
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    host == "i.scdn.co"
        || host.ends_with(".scdn.co")
        || host.ends_with(".spotifycdn.com")
        || host.ends_with(".googleusercontent.com")
        || host.ends_with(".ggpht.com")
        // Imported Apple Music profiles saved before its removal keep their
        // avatar instead of losing it on the next refresh.
        || host == "mzstatic.com"
        || host.ends_with(".mzstatic.com")
}

fn cache_profile_avatar(url: &str, profile_id: Uuid) -> Result<(), String> {
    let parsed = url::Url::parse(url)
        .map_err(|_| "Profile artwork URL is invalid".to_string())?;
    if parsed.scheme() != "https" || parsed.port_or_known_default() != Some(443) || !parsed.username().is_empty() || parsed.password().is_some() {
        return Err("Profile artwork must use a public HTTPS URL".into());
    }
    let host = parsed.host_str().unwrap_or_default();
    if !is_approved_profile_artwork_host(host) {
        return Err("Profile artwork host is not an approved provider CDN".into());
    }
    let client = raptor_audio::public_http_client_builder()
        .timeout(Duration::from_secs(8))
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .map_err(|_| "Could not create the profile-artwork connection".to_string())?;
    let response = client.get(parsed).send()
        .map_err(|_| "Could not retrieve profile artwork".to_string())?;
    if !response.status().is_success() {
        return Err("The provider did not return profile artwork".into());
    }
    if response.content_length().is_some_and(|length| length > 2 * 1024 * 1024) {
        return Err("Profile artwork exceeds the 2 MiB cache limit".into());
    }
    let content_type = response.headers().get(reqwest::header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok()).unwrap_or("")
        .split(';').next().unwrap_or("").trim().to_ascii_lowercase();
    let extension = match content_type.as_str() {
        "image/jpeg" => "jpg",
        "image/png" => "png",
        _ => return Err("Only JPEG and PNG provider artwork is supported".into()),
    };
    let mut limited_response = std::io::Read::take(response, (2 * 1024 * 1024 + 1) as u64);
    let mut bytes = Vec::new();
    std::io::Read::read_to_end(&mut limited_response, &mut bytes)
        .map_err(|_| "Could not read profile artwork".to_string())?;
    if bytes.len() > 2 * 1024 * 1024 {
        return Err("Profile artwork exceeds the 2 MiB cache limit".into());
    }
    let valid_image = if extension == "jpg" {
        bytes.starts_with(&[0xff, 0xd8, 0xff])
    } else {
        bytes.starts_with(b"\x89PNG\r\n\x1a\n")
    };
    if !valid_image {
        return Err("Provider artwork did not match its declared image format".into());
    }
    let destination = profile_avatar_cache_path(profile_id, extension)?;
    let temporary = destination.with_extension(format!("{extension}.{}.tmp", Uuid::new_v4()));
    std::fs::write(&temporary, &bytes)
        .map_err(|_| "Could not cache profile artwork".to_string())?;
    std::fs::rename(&temporary, &destination)
        .map_err(|_| "Could not finalize the profile-artwork cache".to_string())?;
    Ok(())
}

fn load_profile_avatar(profile_id: Uuid) -> slint::Image {
    for extension in ["jpg", "png"] {
        if let Ok(path) = profile_avatar_cache_path(profile_id, extension) {
            if let Ok(image) = slint::Image::load_from_path(&path) {
                return image;
            }
        }
    }
    slint::Image::default()
}

fn refresh_imported_profile_list(ui: &MainWindow, db: &Arc<Mutex<LibraryDatabase>>) {
    let db_lock = db.lock().unwrap();
    let profiles = db_lock.get_imported_profiles().unwrap_or_default();
    let rows = profiles.into_iter().map(|profile| ImportedProfileData {
        id: profile.id.to_string().into(),
        name: profile.display_name.or(profile.username).unwrap_or_else(|| "Imported profile".into()).into(),
        subtitle: format!("{} · imported {}", profile.provider, profile.imported_at).into(),
        avatar: load_profile_avatar(profile.id),
    }).collect::<Vec<_>>();
    ui.set_imported_profile_list(slint::ModelRc::new(slint::VecModel::from(rows)));
}

fn refresh_queue_list(ui: &MainWindow, db: &Arc<Mutex<LibraryDatabase>>) {
    refresh_queue_list_inner(ui, db, true);
}

fn refresh_queue_list_inner(ui: &MainWindow, db: &Arc<Mutex<LibraryDatabase>>, prefetch: bool) {
    let queue_tracks = {
        let db_lock = db.lock().unwrap();
        let mut queue_entries = db_lock.get_queue().unwrap_or_default();
        let all_tracks = db_lock.get_all_unified_tracks().unwrap_or_default();
        let before = queue_entries.len();
        // Drop entries whose track row no longer exists. Leaving them in the
        // database while omitting them from the UI shifted every later row,
        // so clicking a queue row could play or remove a different song.
        queue_entries.retain(|entry| all_tracks.iter().any(|track| track.id == entry.track_id));
        if queue_entries.len() != before {
            let _ = db_lock.save_queue(&queue_entries);
        }
        queue_entries.into_iter()
            .filter_map(|entry| all_tracks.iter().find(|track| track.id == entry.track_id).cloned())
            .collect::<Vec<_>>()
    };
    let slint_queue = unified_tracks_to_slint(&queue_tracks);
    ui.set_queue_list(slint::ModelRc::new(slint::VecModel::from(slint_queue)));
    if !prefetch {
        return;
    }
    let missing = queue_tracks.iter()
        .filter(|track| track_needs_artwork(track))
        .cloned()
        .collect::<Vec<_>>();
    if missing.is_empty() {
        return;
    }
    let ui_weak = ui.as_weak();
    let db = Arc::clone(db);
    std::thread::spawn(move || {
        prefetch_track_artwork(&missing);
        let _ = slint::invoke_from_event_loop(move || {
            if let Some(ui) = ui_weak.upgrade() {
                refresh_queue_list_inner(&ui, &db, false);
            }
        });
    });
}

/// Where user-chosen playlist covers live. The original image is copied here;
/// the playlist row only ever points at Raptor Music's own copy, so moving or
/// deleting the source file later cannot break the playlist.
fn playlist_cover_dir() -> Result<PathBuf, String> {
    let directory = music_data_dir()
        .map_err(|_| "Could not open the Raptor Music data directory".to_string())?
        .join("playlist-covers");
    std::fs::create_dir_all(&directory)
        .map_err(|_| "Could not create the playlist-cover folder".to_string())?;
    Ok(directory)
}

fn import_playlist_cover(source: &Path, playlist_id: Uuid) -> Result<PathBuf, String> {
    let extension = source.extension()
        .and_then(|value| value.to_str())
        .map(|value| value.to_ascii_lowercase())
        .unwrap_or_default();
    if !matches!(extension.as_str(), "png" | "jpg" | "jpeg" | "webp" | "gif") {
        return Err("Choose a PNG, JPEG, WebP or GIF image for the playlist cover".into());
    }
    let metadata = std::fs::metadata(source)
        .map_err(|_| "That image could not be read".to_string())?;
    if !metadata.is_file() {
        return Err("Choose an image file, not a folder".into());
    }
    if metadata.len() > 12 * 1024 * 1024 {
        return Err("Choose a playlist cover smaller than 12 MiB".into());
    }
    let directory = playlist_cover_dir()?;
    let destination = directory.join(format!("{playlist_id}.{extension}"));
    let temporary = directory.join(format!(".{playlist_id}.{}.tmp", Uuid::new_v4()));
    std::fs::copy(source, &temporary)
        .map_err(|error| format!("Could not copy that image: {error}"))?;
    std::fs::rename(&temporary, &destination)
        .map_err(|error| format!("Could not save that playlist cover: {error}"))?;
    // A new cover in a different format must not leave the old one behind.
    for old_extension in ["png", "jpg", "jpeg", "webp", "gif"] {
        let old = directory.join(format!("{playlist_id}.{old_extension}"));
        if old != destination {
            let _ = std::fs::remove_file(old);
        }
    }
    Ok(destination)
}

/// Delete a cover only when it is one of our generated copies. A legacy row
/// that somehow points inside the user's own Pictures folder is left alone.
fn remove_generated_playlist_cover(path: &Path) {
    let Ok(directory) = playlist_cover_dir() else { return };
    let Ok(parent) = path.parent().ok_or(()) else { return };
    if parent == directory {
        let _ = std::fs::remove_file(path);
    }
}

fn music_data_dir() -> Result<PathBuf, Box<dyn std::error::Error>> {
    let base = if let Some(xdg) = std::env::var_os("XDG_DATA_HOME") {
        PathBuf::from(xdg)
    } else if let Some(home) = std::env::var_os("HOME") {
        PathBuf::from(home).join(".local").join("share")
    } else {
        return Err("Neither XDG_DATA_HOME nor HOME is set".into());
    };
    let dir = base.join("raptor-music");
    std::fs::create_dir_all(&dir)?;
    Ok(dir)
}

fn walk_dir_and_import(dir: &std::path::Path, db: &mut LibraryDatabase) {
    let mut visited_directories = HashSet::new();
    walk_dir_and_import_inner(dir, db, &mut visited_directories);
}

fn walk_dir_and_import_inner(
    dir: &std::path::Path,
    db: &mut LibraryDatabase,
    visited_directories: &mut HashSet<PathBuf>,
) {
    // Directory symlinks are followed by Path::is_dir(). Track canonical
    // locations so a Music folder containing a link to one of its parents
    // cannot recurse forever or import the same directory repeatedly.
    let canonical_dir = std::fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());
    if !visited_directories.insert(canonical_dir) {
        return;
    }

    let entries = match std::fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(_) => return,
    };

    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            walk_dir_and_import_inner(&path, db, visited_directories);
            continue;
        }

        let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
            continue;
        };
        let ext_lower = ext.to_ascii_lowercase();
        if !matches!(
            ext_lower.as_str(),
            "aac" | "aif" | "aiff" | "alac" | "caf" | "flac" | "m4a" |
            "mp3" | "mp4" | "ogg" | "opus" | "wav"
        ) {
            continue;
        }

        let metadata = match AudioDecoder::extract_metadata(&path) {
            Ok(metadata) => metadata,
            Err(_) => continue,
        };
        let stable_id = LibraryDatabase::generate_stable_track_id(&path, "local");
        let track = Track {
            id: stable_id,
            title: metadata.title,
            artist: metadata.artist,
            album: metadata.album,
            duration_secs: metadata.duration_secs,
            source: PlaybackSource::LocalFile { path: path.clone() },
        };
        let _ = db.upsert_track(&track);
    }
}

#[cfg(test)]
mod local_library_visibility_tests {
    use super::*;

    fn sample_track(source: PlaybackSource) -> Track {
        Track {
            id: Uuid::new_v4(),
            title: "Sample".into(),
            artist: "Artist".into(),
            album: None,
            duration_secs: Some(60),
            source,
        }
    }

    #[test]
    fn local_library_view_excludes_remote_catalog_tracks() {
        let local = sample_track(PlaybackSource::LocalFile { path: PathBuf::from("/music/local.flac") });
        let remote = sample_track(PlaybackSource::RemoteStream {
            provider_id: "audius".into(), provider_track_id: "remote-123".into(),
        });
        assert!(is_local_track(&local));
        assert!(!is_local_track(&remote));
    }

    #[test]
    fn profile_artwork_host_allowlist_accepts_provider_cdns_without_suffix_spoofing() {
        assert!(is_approved_profile_artwork_host("i.scdn.co"));
        assert!(is_approved_profile_artwork_host("lh3.googleusercontent.com"));
        assert!(is_approved_profile_artwork_host("is1-ssl.mzstatic.com"));
        assert!(is_approved_profile_artwork_host("mzstatic.com"));
        assert!(!is_approved_profile_artwork_host("notmzstatic.com"));
        assert!(!is_approved_profile_artwork_host("mzstatic.com.attacker.invalid"));
        assert!(!is_approved_profile_artwork_host("attacker.invalid"));
    }

    #[test]
    fn discord_presence_templates_replace_track_placeholders() {
        assert_eq!(
            render_presence_template("Listening to {title}", "Night Drive", "Example Artist", "Playing"),
            "Listening to Night Drive"
        );
        assert_eq!(
            render_presence_template("by {artist} · {title}", "Night Drive", "Example Artist", "Playing"),
            "by Example Artist · Night Drive"
        );
    }

    fn youtube_unified(artwork_url: Option<&str>) -> UnifiedTrack {
        UnifiedTrack::from_provider(
            ProviderTrackRecord {
                source: AudioSourceKind::YouTube,
                source_track_id: "dQw4w9WgXcQ".into(),
                title: "Never Gonna Give You Up".into(),
                artists: vec!["Rick Astley".into()],
                album: None,
                artwork_url: artwork_url.map(|url| url.to_string()),
                duration_secs: Some(213),
                isrc: None,
            },
            PlaybackAccess::DirectStream,
            PlaybackTarget::Native(PlaybackSource::RemoteStream {
                provider_id: "youtube".into(),
                provider_track_id: "dQw4w9WgXcQ".into(),
            }),
        )
    }

    #[test]
    fn youtube_rows_without_artwork_use_the_video_thumbnail() {
        let track = youtube_unified(None);
        assert_eq!(
            unified_track_artwork_url(&track).as_deref(),
            Some("https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg")
        );
    }

    #[test]
    fn explicit_provider_artwork_wins_over_the_thumbnail() {
        let track = youtube_unified(Some("https://i.scdn.co/image/example"));
        assert_eq!(
            unified_track_artwork_url(&track).as_deref(),
            Some("https://i.scdn.co/image/example")
        );
    }

    #[test]
    fn invalid_youtube_ids_do_not_become_thumbnail_paths() {
        assert!(youtube_thumbnail_url("../../etc").is_none());
        assert!(youtube_thumbnail_url("short").is_none());
        assert!(youtube_thumbnail_url("dQw4w9WgXcQ/extra").is_none());
    }
}

#[cfg(test)]
mod search_scope_tests {
    use super::*;

    #[test]
    fn scoped_search_prefixes_update_the_field_and_drop_the_prefix() {
        assert_eq!(
            split_scoped_query("artist: Radiohead"),
            (SearchScope::Artist, "Radiohead".to_string())
        );
        assert_eq!(
            split_scoped_query("album: In Rainbows"),
            (SearchScope::Album, "In Rainbows".to_string())
        );
        assert_eq!(
            split_scoped_query("song: Weird Fishes"),
            (SearchScope::Title, "Weird Fishes".to_string())
        );
        assert_eq!(
            split_scoped_query("track: Weird Fishes"),
            (SearchScope::Title, "Weird Fishes".to_string())
        );
        assert_eq!(
            split_scoped_query("Radiohead"),
            (SearchScope::All, "Radiohead".to_string())
        );
    }
}

#[cfg(test)]
mod imported_profile_tests {
    use super::*;

    fn imported_track(source_id: &str, title: &str, artist: &str) -> profile_import::ImportedTrack {
        profile_import::ImportedTrack {
            source_id: Some(source_id.into()),
            title: title.into(),
            artist: artist.into(),
            album: None,
            artwork_url: None,
            duration_secs: None,
        }
    }

    fn search_result(title: &str, artist: &str, album: &str) -> UnifiedTrack {
        UnifiedTrack {
            id: Uuid::new_v4(),
            source: AudioSourceKind::YouTube,
            source_track_id: title.to_lowercase().replace(' ', "-"),
            title: title.into(),
            artists: vec![artist.into()],
            album: Some(album.into()),
            artwork_url: None,
            duration_secs: Some(180),
            isrc: None,
            access: PlaybackAccess::DirectStream,
            target: PlaybackTarget::Unavailable,
        }
    }

    #[test]
    fn search_results_fill_artist_and_album_filters() {
        let tracks = vec![
            search_result("One", "The Artist", "Same Album"),
            search_result("Two", "The Artist", "Same Album"),
            search_result("Three", "Other Artist", "Other Album"),
        ];
        let mut albums = Vec::new();
        add_derived_albums(&mut albums, &tracks);
        assert_eq!(albums.len(), 2);
        assert_eq!(albums[0].title, "Same Album");
        assert_eq!(albums[0].creator, "The Artist");
        assert_eq!(albums[0].provider, "search");
        assert_eq!(collection_provider_label(&albums[0].provider), "Search results");

        let mut artists = Vec::new();
        add_derived_artists(&mut artists, &tracks);
        assert_eq!(artists.len(), 2);
        assert_eq!(artists[0].name, "The Artist");
        assert_eq!(artists[0].provider, "search");
    }

    #[test]
    fn stale_spotify_lookups_cannot_claim_a_newer_session() {
        let current = Uuid::new_v4();
        let stale = Uuid::new_v4();
        assert!(active_session_matches(Some(current), current));
        assert!(!active_session_matches(Some(current), stale));
        assert!(!active_session_matches(None, current));
    }

    #[test]
    fn removed_catalogues_are_refused_before_playback() {
        assert!(is_removed_catalogue(&AudioSourceKind::AppleMusic));
        assert!(is_removed_catalogue(&AudioSourceKind::Jamendo));
        assert!(is_removed_catalogue(&AudioSourceKind::MusicBrainz));
        assert!(is_removed_catalogue(&AudioSourceKind::Tidal));
        assert!(!is_removed_catalogue(&AudioSourceKind::Spotify));
        assert!(!is_removed_catalogue(&AudioSourceKind::YouTube));
        assert!(!is_removed_catalogue(&AudioSourceKind::Local));
    }

    #[test]
    fn an_old_removed_provider_track_row_still_deserializes() {
        // The whole stored row must keep parsing, not only its source name.
        let row = serde_json::json!({
            "id": Uuid::new_v4().to_string(),
            "source": "apple_music",
            "source_track_id": "old-preview-1",
            "title": "Old Row",
            "artists": ["Artist"],
            "album": null,
            "artwork_url": null,
            "duration_secs": null,
            "isrc": null,
            "access": "unavailable",
            "target": "unavailable"
        });
        let track: UnifiedTrack = serde_json::from_value(row).unwrap();
        assert_eq!(track.title, "Old Row");
        assert!(is_removed_catalogue(&track.source));
    }

    #[test]
    fn old_provider_rows_still_deserialize_and_are_refused() {
        // Old library rows are stored as JSON. Their source names must keep
        // parsing after the provider code is deleted, so the rows load and the
        // app can refuse them instead of failing the whole library read.
        for kind in [
            AudioSourceKind::AppleMusic,
            AudioSourceKind::Jamendo,
            AudioSourceKind::MusicBrainz,
            AudioSourceKind::Tidal,
        ] {
            let stored = serde_json::to_string(&kind).unwrap();
            let parsed: AudioSourceKind = serde_json::from_str(&stored).unwrap();
            assert_eq!(parsed, kind);
            assert!(is_removed_catalogue(&parsed));
        }
    }

    #[test]
    fn spotify_import_creates_playable_playlists_and_is_idempotent() {
        let db = LibraryDatabase::new(":memory:").unwrap();
        let mut lead = imported_track("5iAE3uBqaZm9aHUx9yy6a0", "KATAMARI", "femtanyl");
        lead.artwork_url = Some("https://i.scdn.co/image/example".into());
        lead.duration_secs = Some(121);
        let profile = profile_import::ImportedProfile {
            source: "Spotify account".into(),
            playlists: vec![profile_import::ImportedPlaylist {
                source_id: Some("playlist-1".into()),
                name: "Night drive".into(),
                tracks: vec![lead],
                ..profile_import::ImportedPlaylist::default()
            }],
            saved_tracks: vec![imported_track("spotify:track:07Lnncx7fTArEe4BHLnLWJ", "ALL THE TIME", "femtanyl")],
            ..profile_import::ImportedProfile::default()
        };

        assert_eq!(materialize_imported_profile(&db, "spotify", &profile).unwrap(), (2, 2));
        let playlists = db.get_playlists().unwrap();
        assert_eq!(playlists.len(), 2);
        let night = playlists.iter().find(|playlist| playlist.name == "Night drive").unwrap();
        let tracks = db.get_playlist_tracks(night.id).unwrap();
        assert_eq!(tracks.len(), 1);
        assert!(matches!(tracks[0].source, PlaybackSource::Unknown { .. }));
        let unified = db.get_unified_track(tracks[0].id).unwrap().unwrap();
        assert_eq!(unified.artwork_url.as_deref(), Some("https://i.scdn.co/image/example"));
        assert_eq!(unified.duration_secs, Some(121));
        // Reconnecting the same account must not add duplicate playlists.
        assert_eq!(materialize_imported_profile(&db, "spotify", &profile).unwrap(), (0, 0));
        assert_eq!(db.get_playlists().unwrap().len(), 2);
    }

    #[test]
    fn youtube_music_import_creates_native_ytdlp_tracks() {
        let db = LibraryDatabase::new(":memory:").unwrap();
        let profile = profile_import::ImportedProfile {
            source: "YouTube Music account".into(),
            playlists: vec![profile_import::ImportedPlaylist {
                source_id: Some("PL-test".into()),
                name: "Liked mix".into(),
                tracks: vec![imported_track("dQw4w9WgXcQ", "Night Drive", "Independent Artist")],
                ..profile_import::ImportedPlaylist::default()
            }],
            ..profile_import::ImportedProfile::default()
        };
        assert_eq!(materialize_imported_profile(&db, "youtube_music", &profile).unwrap(), (1, 1));
        let playlist = db.get_playlists().unwrap().remove(0);
        let track = db.get_playlist_tracks(playlist.id).unwrap().remove(0);
        let unified = db.get_unified_track(track.id).unwrap().unwrap();
        assert!(matches!(
            unified.target,
            PlaybackTarget::Native(PlaybackSource::RemoteStream { ref provider_id, .. })
                if provider_id == "youtube"
        ));
    }

    #[test]
    fn profile_provider_keys_keep_youtube_and_youtube_music_apart() {
        assert_eq!(imported_profile_provider_key("spotify"), Some("spotify"));
        assert_eq!(imported_profile_provider_key("youtube_music"), Some("youtube_music"));
        assert_eq!(imported_profile_provider_key("YouTube Music account"), Some("youtube_music"));
        assert_eq!(imported_profile_provider_key("youtube"), Some("youtube"));
        assert_eq!(imported_profile_provider_key("YouTube Data API account"), Some("youtube"));
        assert_eq!(imported_profile_provider_key("Imported profile"), None);
    }

    #[test]
    fn youtube_data_import_creates_playable_youtube_tracks() {
        let db = LibraryDatabase::new(":memory:").unwrap();
        let profile = profile_import::ImportedProfile {
            source: "YouTube Data API account".into(),
            playlists: vec![profile_import::ImportedPlaylist {
                source_id: Some("PL-youtube".into()),
                name: "Watch later mix".into(),
                tracks: vec![imported_track("dQw4w9WgXcQ", "Video Song", "Independent Channel")],
                ..profile_import::ImportedPlaylist::default()
            }],
            ..profile_import::ImportedProfile::default()
        };
        assert_eq!(materialize_imported_profile(&db, "youtube", &profile).unwrap(), (1, 1));
        let playlist = db.get_playlists().unwrap().remove(0);
        let track = db.get_playlist_tracks(playlist.id).unwrap().remove(0);
        let unified = db.get_unified_track(track.id).unwrap().unwrap();
        assert_eq!(unified.source, AudioSourceKind::YouTube);
        assert!(matches!(
            unified.target,
            PlaybackTarget::Native(PlaybackSource::RemoteStream { ref provider_id, .. })
                if provider_id == "youtube"
        ));
    }

    #[test]
    fn unavailable_spotify_export_rows_are_not_imported_as_playable() {
        assert!(imported_track_source_id("spotify", "spotify-export-unavailable-row-3").is_none());
        assert_eq!(
            imported_track_source_id("spotify", "https://open.spotify.com/track/5iAE3uBqaZm9aHUx9yy6a0?si=x"),
            Some("5iAE3uBqaZm9aHUx9yy6a0".into())
        );
    }
}

#[cfg(test)]
mod search_fallback_tests {
    use super::*;

    #[test]
    fn provider_fallback_needs_a_provider_that_answered() {
        let error = Some("timeout".to_string());
        let answered: Option<String> = None;
        assert!(provider_fallback_allowed(true, &[&error, &answered]));
        assert!(!provider_fallback_allowed(false, &[&error, &answered]));
        assert!(!provider_fallback_allowed(true, &[&error, &error]));
    }

    #[test]
    fn provider_fallback_only_runs_for_punctuation_changes() {
        assert_eq!(fallback_search_query("R&B"), Some("r b".to_string()));
        assert_eq!(fallback_search_query(" AC/DC "), Some("ac dc".to_string()));
        assert_eq!(fallback_search_query("blue moon"), None);
        assert_eq!(fallback_search_query("r b"), None);
        assert_eq!(fallback_search_query("   "), None);
    }
}

#[cfg(test)]
mod podcast_feed_decode_tests {
    use super::*;

    #[test]
    fn uses_the_xml_declared_charset_when_the_header_has_none() {
        let body = b"<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?>\
<rss><channel><item><title>Caf\xe9</title></item></channel></rss>";
        let text = decode_feed_body(body, Some("text/xml"));
        assert!(text.contains("Café"), "decoded feed: {text}");
    }

    #[test]
    fn prefers_the_content_type_charset() {
        let text = decode_feed_body(b"Caf\xe9", Some("text/xml; charset=ISO-8859-1"));
        assert!(text.contains("Café"), "decoded feed: {text}");
    }
}
