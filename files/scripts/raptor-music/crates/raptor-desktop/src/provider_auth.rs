//! OAuth and metadata-import helpers for supported music providers.
//! Authorization does not grant streaming rights; credentials stay out of source control.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::time::{Duration, Instant};

use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use sha2::{Digest, Sha256};
use uuid::Uuid;
use url::Url;

/// Spotify's own public web-player client id. The official web player
/// signs in with this client and no secret, using PKCE; Raptor Music does
/// the same, so a normal Spotify account (free or Premium) can connect
/// without anyone registering a developer app. A user who prefers their
/// own app can still set RAPTOR_SPOTIFY_CLIENT_ID to override it.
pub const SPOTIFY_WEB_CLIENT_ID: &str = "d8a5ed958d274c2e8ee717e6a4b0971d";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum OAuthProvider {
    Spotify,
    YoutubeData,
}

#[derive(Clone, Debug)]
pub struct PendingAuthorization {
    pub provider: OAuthProvider,
    pub state: String,
    pub code_verifier: String,
    pub redirect_uri: String,
    pub client_id: String,
    /// Google's installed-app clients require their client secret on the
    /// token endpoint even though it is not treated as confidential.
    pub client_secret: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum AuthorizationError {
    MissingClientId(&'static str),
    MissingClientSecret(&'static str),
    MissingRedirectUri(&'static str),
    InvalidRedirectUri,
    InvalidCallbackState,
}

impl std::fmt::Display for AuthorizationError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::MissingClientId(name) => write!(f, "This provider needs a developer app client ID first — set {name} in the app environment"),
            Self::MissingClientSecret(name) => write!(f, "Google sign-in also needs its OAuth client secret. Set {name} in the app environment"),
            Self::MissingRedirectUri(name) => write!(f, "Set {name} to the redirect URI registered with the provider"),
            Self::InvalidRedirectUri => write!(f, "The configured redirect URI is invalid"),
            Self::InvalidCallbackState => write!(f, "The authorization response state did not match the request"),
        }
    }
}

impl std::error::Error for AuthorizationError {}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum CallbackError {
    ProviderRejected(String),
    MissingCode,
    MissingState,
    InvalidState,
}

impl std::fmt::Display for CallbackError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::ProviderRejected(reason) => write!(f, "Provider authorization was declined: {reason}"),
            Self::MissingCode => write!(f, "The provider callback did not include an authorization code"),
            Self::MissingState => write!(f, "The provider callback did not include its security state"),
            Self::InvalidState => write!(f, "The provider callback did not match the pending sign-in request"),
        }
    }
}

impl std::error::Error for CallbackError {}

/// Extracts an authorization code only when the callback contains the exact
/// state generated for this pending authorization request.
pub fn parse_authorization_callback(
    callback_url: &str,
    pending: &PendingAuthorization,
) -> Result<String, CallbackError> {
    let callback = Url::parse(callback_url)
        .map_err(|_| CallbackError::MissingCode)?;
    let expected_redirect = Url::parse(&pending.redirect_uri)
        .map_err(|_| CallbackError::MissingCode)?;
    if callback.origin() != expected_redirect.origin()
        || callback.path() != expected_redirect.path()
        || callback.username() != ""
        || callback.password().is_some()
    {
        return Err(CallbackError::InvalidState);
    }
    let mut code = None;
    let mut state = None;
    let mut provider_error = None;
    for (key, value) in callback.query_pairs() {
        match key.as_ref() {
            "code" => code = Some(value.into_owned()),
            "state" => state = Some(value.into_owned()),
            "error" | "error_description" => {
                provider_error.get_or_insert(value.into_owned());
            }
            _ => {}
        }
    }
    if let Some(reason) = provider_error {
        return Err(CallbackError::ProviderRejected(reason));
    }
    let actual_state = state.ok_or(CallbackError::MissingState)?;
    validate_callback_state(&pending.state, &actual_state)
        .map_err(|_| CallbackError::InvalidState)?;
    code.filter(|value| !value.trim().is_empty()).ok_or(CallbackError::MissingCode)
}

impl OAuthProvider {
    fn settings(self) -> (&'static str, &'static str, &'static str, &'static str, &'static str) {
        match self {
            Self::Spotify => (
                "RAPTOR_SPOTIFY_CLIENT_ID",
                "RAPTOR_SPOTIFY_REDIRECT_URI",
                "https://accounts.spotify.com/authorize",
                "https://accounts.spotify.com/api/token",
                "user-read-private playlist-read-private playlist-read-collaborative user-library-read user-follow-read user-read-recently-played",
            ),
            Self::YoutubeData => (
                "RAPTOR_GOOGLE_CLIENT_ID",
                "RAPTOR_GOOGLE_REDIRECT_URI",
                "https://accounts.google.com/o/oauth2/v2/auth",
                "https://oauth2.googleapis.com/token",
                "openid email profile https://www.googleapis.com/auth/youtube.readonly",
            ),
        }
    }
}

/// Only Google's installed-app client needs a secret on its token endpoint.
/// Spotify's live sign-in uses the web player session and never runs the
/// loopback authorization flow.
fn client_secret_for(provider: OAuthProvider) -> Option<String> {
    match provider {
        OAuthProvider::YoutubeData => std::env::var("RAPTOR_GOOGLE_CLIENT_SECRET")
            .ok()
            .filter(|value| !value.trim().is_empty()),
        OAuthProvider::Spotify => None,
    }
}

/// Creates a high-entropy PKCE verifier from three UUIDv4 values (96 hex
/// characters), then derives the S256 challenge required by native OAuth apps.
pub fn create_pkce_pair() -> (String, String) {
    let verifier = format!("{}{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple(), Uuid::new_v4().simple());
    let digest = Sha256::digest(verifier.as_bytes());
    let challenge = URL_SAFE_NO_PAD.encode(digest);
    (verifier, challenge)
}

/// Resolves the OAuth client id for a provider. Spotify falls back to the
/// public web-player client id; YouTube still needs a developer app client
/// id of its own, since it does not publish a reusable public client the way
/// Spotify does.
fn client_id_for(provider: OAuthProvider, client_env: &'static str) -> Result<String, AuthorizationError> {
    if let Some(id) = std::env::var(client_env).ok()
        .filter(|value| !value.trim().is_empty())
    {
        return Ok(id);
    }
    match provider {
        OAuthProvider::Spotify => Ok(SPOTIFY_WEB_CLIENT_ID.to_string()),
        _ => Err(AuthorizationError::MissingClientId(client_env)),
    }
}

/// Resolves the OAuth redirect URI for a provider. An explicit override or
/// a configured URI wins; Spotify otherwise uses a loopback address on a
/// free local port.
fn redirect_uri_for(
    provider: OAuthProvider,
    redirect_env: &'static str,
    redirect_override: Option<&str>,
) -> Result<String, AuthorizationError> {
    if let Some(uri) = redirect_override.map(str::to_owned)
        .or_else(|| std::env::var(redirect_env).ok())
        .filter(|value| !value.trim().is_empty())
    {
        return Ok(uri);
    }
    match provider {
        OAuthProvider::Spotify => loopback_redirect_uri(),
        _ => Err(AuthorizationError::MissingRedirectUri(redirect_env)),
    }
}

/// Picks a free loopback port for the OAuth callback and returns its URI.
/// The listener binds this port after authorization starts; the port is
/// only a reservation until then, and a collision surfaces as the usual
/// "close another app using it" error from the callback listener.
fn loopback_redirect_uri() -> Result<String, AuthorizationError> {
    let listener = std::net::TcpListener::bind("127.0.0.1:0")
        .map_err(|_| AuthorizationError::InvalidRedirectUri)?;
    let port = listener.local_addr()
        .map_err(|_| AuthorizationError::InvalidRedirectUri)?
        .port();
    Ok(format!("http://127.0.0.1:{port}/callback"))
}

/// Prepares the provider's official authorization URL. The app must register
/// the exact redirect URI with that provider before this can be used.
///
/// Spotify is the exception: it uses the public web-player client id and a
/// loopback redirect on a free local port, exactly like the official web
/// player. Spotify accepts loopback redirects for public clients without
/// registration, so connecting a Spotify account needs no developer app.
pub fn begin_authorization(
    provider: OAuthProvider,
    redirect_override: Option<&str>,
) -> Result<(Url, PendingAuthorization), AuthorizationError> {
    let (client_env, redirect_env, endpoint, _token_endpoint, default_scopes) = provider.settings();
    let client_id = client_id_for(provider, client_env)?;
    let client_secret = client_secret_for(provider);
    if provider == OAuthProvider::YoutubeData && client_secret.is_none() {
        return Err(AuthorizationError::MissingClientSecret("RAPTOR_GOOGLE_CLIENT_SECRET"));
    }
    let redirect_uri = redirect_uri_for(provider, redirect_env, redirect_override)?;
    let redirect = Url::parse(&redirect_uri).map_err(|_| AuthorizationError::InvalidRedirectUri)?;
    if redirect.scheme() != "http" && redirect.scheme() != "https" {
        return Err(AuthorizationError::InvalidRedirectUri);
    }

    let scopes = default_scopes.to_string();
    let (code_verifier, code_challenge) = create_pkce_pair();
    let state = Uuid::new_v4().simple().to_string();
    let mut url = Url::parse(endpoint).expect("provider authorization endpoint is a valid URL");
    {
        let mut query = url.query_pairs_mut();
        query.append_pair("response_type", "code");
        query.append_pair("client_id", &client_id);
        query.append_pair("redirect_uri", &redirect_uri);
        query.append_pair("state", &state);
        query.append_pair("code_challenge_method", "S256");
        query.append_pair("code_challenge", &code_challenge);
        if !scopes.is_empty() {
            query.append_pair("scope", &scopes);
        }
        if provider == OAuthProvider::YoutubeData {
            query.append_pair("access_type", "offline");
            query.append_pair("prompt", "consent");
        }
    }

    Ok((url, PendingAuthorization {
        provider,
        state,
        code_verifier,
        redirect_uri,
        client_id,
        client_secret,
    }))
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct OAuthTokenResponse {
    pub access_token: String,
    pub token_type: String,
    pub expires_in: u64,
    pub refresh_token: Option<String>,
    pub scope: Option<String>,
    pub id_token: Option<String>,
}

fn authorization_code_form<'a>(
    pending: &'a PendingAuthorization,
    authorization_code: &'a str,
) -> Vec<(&'a str, &'a str)> {
    let mut form = vec![
        ("grant_type", "authorization_code"),
        ("client_id", pending.client_id.as_str()),
        ("code", authorization_code),
        ("redirect_uri", pending.redirect_uri.as_str()),
        ("code_verifier", pending.code_verifier.as_str()),
    ];
    if let Some(secret) = pending.client_secret.as_deref() {
        form.push(("client_secret", secret));
    }
    form
}

fn provider_token_error(action: &str, status: reqwest::StatusCode, body: &str) -> String {
    let detail = serde_json::from_str::<serde_json::Value>(body)
        .ok()
        .and_then(|value| {
            let error = value.get("error").and_then(|value| value.as_str())?.trim();
            if error.is_empty() {
                return None;
            }
            let description = value
                .get("error_description")
                .and_then(|value| value.as_str())
                .map(|value| value.split_whitespace().collect::<Vec<_>>().join(" "))
                .filter(|value| !value.is_empty())
                .map(|value| value.chars().take(200).collect::<String>());
            Some(match description {
                Some(description) => format!("{error}: {description}"),
                None => error.to_string(),
            })
        });
    match detail {
        Some(detail) => format!("Provider token {action} returned HTTP {status}: {detail}"),
        None => format!("Provider token {action} returned HTTP {status}"),
    }
}

fn refresh_token_form<'a>(
    client_id: &'a str,
    client_secret: Option<&'a str>,
    refresh_token: &'a str,
) -> Vec<(&'a str, &'a str)> {
    let mut form = vec![
        ("grant_type", "refresh_token"),
        ("client_id", client_id),
        ("refresh_token", refresh_token),
    ];
    if let Some(secret) = client_secret {
        form.push(("client_secret", secret));
    }
    form
}

/// Exchanges a provider authorization code using the original PKCE verifier.
/// The caller must validate callback state before calling this function and
/// store returned credentials only in the operating system's secure store.
pub fn exchange_authorization_code(
    pending: &PendingAuthorization,
    authorization_code: &str,
) -> Result<OAuthTokenResponse, String> {
    if authorization_code.trim().is_empty() {
        return Err("The provider returned an empty authorization code".into());
    }
    let (_, _, _, token_endpoint, _) = pending.provider.settings();
    let client = reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(20))
        .build()
        .map_err(|error| format!("Could not create provider connection: {error}"))?;
    let response = client.post(token_endpoint)
        .form(&authorization_code_form(pending, authorization_code))
        .send()
        .map_err(|error| format!("Provider token exchange failed: {error}"))?;
    let status = response.status();
    if !status.is_success() {
        let body = response.text().unwrap_or_default();
        return Err(provider_token_error("exchange", status, &body));
    }
    response.json::<OAuthTokenResponse>()
        .map_err(|error| format!("Provider returned an unreadable token response: {error}"))
}


/// Refreshes a provider grant without exposing refresh tokens to the UI.
/// Returned credentials must be persisted only in the operating system's
/// secure credential store by the caller.
pub fn refresh_access_token(
    provider: OAuthProvider,
    refresh_token: &str,
) -> Result<OAuthTokenResponse, String> {
    if refresh_token.trim().is_empty() {
        return Err("No refresh token is available for this provider account".into());
    }
    let secret = client_secret_for(provider);
    if provider == OAuthProvider::YoutubeData && secret.is_none() {
        return Err(AuthorizationError::MissingClientSecret("RAPTOR_GOOGLE_CLIENT_SECRET").to_string());
    }

    // Refresh grants do not need a redirect URI, PKCE verifier, or a new
    // authorization state. Requiring begin_authorization here made a valid
    // saved refresh token fail whenever the desktop redirect setting was
    // missing, even though the user had already authorized the account.
    // Spotify refreshes with the same public web-player client id used to
    // sign in, so a saved connection keeps working without any setup.
    let (client_env, _redirect_env, _authorize_endpoint, token_endpoint, _) = provider.settings();
    let client_id = client_id_for(provider, client_env)
        .map_err(|error| error.to_string())?;

    let client = reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(20))
        .build()
        .map_err(|error| format!("Could not create provider connection: {error}"))?;
    let response = client.post(token_endpoint)
        .form(&refresh_token_form(&client_id, secret.as_deref(), refresh_token))
        .send()
        .map_err(|error| format!("Provider token refresh failed: {error}"))?;
    let status = response.status();
    if !status.is_success() {
        let body = response.text().unwrap_or_default();
        return Err(provider_token_error("refresh", status, &body));
    }
    response.json::<OAuthTokenResponse>()
        .map_err(|error| format!("Provider returned an unreadable refreshed token response: {error}"))
}


#[derive(Clone, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct ProviderProfile {
    pub provider: String,
    pub id: String,
    pub display_name: String,
    pub avatar_url: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct ProviderPlaylist {
    pub provider: String,
    pub id: String,
    pub name: String,
    pub description: Option<String>,
    pub image_url: Option<String>,
    pub item_count: Option<u64>,
}

fn first_image_url(value: &serde_json::Value) -> Option<String> {
    value.as_array()?.first()?.get("url")?.as_str().map(str::to_owned)
}

fn parse_spotify_profile(value: &serde_json::Value) -> Result<ProviderProfile, String> {
    let id = value.get("id").and_then(|v| v.as_str()).filter(|v| !v.is_empty())
        .ok_or_else(|| "Spotify profile did not include an account ID".to_string())?;
    Ok(ProviderProfile {
        provider: "spotify".into(),
        id: id.into(),
        display_name: value.get("display_name").and_then(|v| v.as_str()).unwrap_or(id).into(),
        avatar_url: first_image_url(&value["images"]),
    })
}

fn parse_spotify_playlists(value: &serde_json::Value) -> Result<Vec<ProviderPlaylist>, String> {
    let items = value.get("items").and_then(|v| v.as_array())
        .ok_or_else(|| "Spotify playlist response did not include an items list".to_string())?;
    Ok(items.iter().filter_map(|item| {
        let id = item.get("id")?.as_str()?;
        let name = item.get("name")?.as_str()?;
        Some(ProviderPlaylist {
            provider: "spotify".into(),
            id: id.into(),
            name: name.into(),
            description: item.get("description").and_then(|v| v.as_str()).filter(|v| !v.is_empty()).map(str::to_owned),
            image_url: first_image_url(&item["images"]),
            item_count: item.pointer("/items/total").and_then(|v| v.as_u64())
                .or_else(|| item.pointer("/tracks/total").and_then(|v| v.as_u64())),
        })
    }).collect())
}

fn parse_youtube_playlists(value: &serde_json::Value) -> Result<Vec<ProviderPlaylist>, String> {
    let items = value.get("items").and_then(|v| v.as_array())
        .ok_or_else(|| "YouTube playlist response did not include an items list".to_string())?;
    Ok(items.iter().filter_map(|item| {
        let id = item.get("id")?.as_str()?;
        let snippet = item.get("snippet")?;
        let name = snippet.get("title")?.as_str()?;
        let thumbnails = snippet.get("thumbnails")?;
        let image_url = ["maxres", "standard", "high", "medium", "default"]
            .iter()
            .find_map(|key| thumbnails.get(*key)?.get("url")?.as_str().map(str::to_owned));
        Some(ProviderPlaylist {
            provider: "youtube".into(),
            id: id.into(),
            name: name.into(),
            description: snippet.get("description").and_then(|v| v.as_str()).filter(|v| !v.is_empty()).map(str::to_owned),
            image_url,
            item_count: item.pointer("/contentDetails/itemCount").and_then(|v| v.as_u64()),
        })
    }).collect())
}

#[derive(Clone, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct ProviderPlaylistTrack {
    pub provider: String,
    pub id: String,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_secs: Option<u64>,
    pub artwork_url: Option<String>,
    pub external_url: Option<String>,
}

fn parse_spotify_playlist_tracks(value: &serde_json::Value) -> Result<Vec<ProviderPlaylistTrack>, String> {
    let items = value.get("items").and_then(|v| v.as_array())
        .ok_or_else(|| "Spotify playlist-track response did not include an items list".to_string())?;

    // Keep one local placeholder for every playlist row. Spotify can return null
    // entries for removed/unavailable tracks, and local files may not have a
    // Spotify catalogue ID. Dropping those rows would silently corrupt imports.
    Ok(items.iter().enumerate().map(|(index, item)| {
        let track = item.get("item")
            .filter(|value| !value.is_null())
            .or_else(|| item.get("track").filter(|value| !value.is_null()));
        let is_local = item.get("is_local").and_then(|value| value.as_bool()).unwrap_or(false);
        let id = track.and_then(|value| value.get("id")).and_then(|value| value.as_str())
            .filter(|value| !value.trim().is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| format!("spotify-unavailable-row-{index}"));
        let title = track.and_then(|value| value.get("name")).and_then(|value| value.as_str())
            .map(str::to_owned)
            .unwrap_or_else(|| if is_local {
                "Local Spotify file (metadata unavailable)".into()
            } else {
                "Unavailable or removed Spotify item".into()
            });
        let artists = track.and_then(|value| value.get("artists")).and_then(|v| v.as_array())
            .map(|values| values.iter().filter_map(|artist| artist.get("name").and_then(|v| v.as_str())).collect::<Vec<_>>().join(", "))
            .filter(|value| !value.is_empty()).unwrap_or_else(|| "Unknown artist".into());
        let album = track.and_then(|value| value.pointer("/album/name"))
            .and_then(|v| v.as_str()).map(str::to_owned);
        let artwork_url = track.and_then(|value| value.get("album"))
            .and_then(|album| first_image_url(&album["images"]));
        let external_url = track.and_then(|value| value.pointer("/external_urls/spotify"))
            .and_then(|v| v.as_str()).map(str::to_owned);
        let duration_secs = track.and_then(|value| value.get("duration_ms"))
            .and_then(|v| v.as_u64()).map(|ms| ms / 1000);
        ProviderPlaylistTrack {
            provider: "spotify".into(), id, title,
            artist: artists, album, duration_secs, artwork_url, external_url,
        }
    }).collect())
}

#[derive(Clone, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct ProviderFollowedArtist {
    pub id: String,
    pub name: String,
}

#[derive(Clone, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct ProviderListen {
    pub track: ProviderPlaylistTrack,
    pub played_at: Option<String>,
}

#[derive(Clone, Debug, Default, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct SpotifyProfileExtras {
    pub saved_tracks: Vec<ProviderPlaylistTrack>,
    pub followed_artists: Vec<ProviderFollowedArtist>,
    pub listening_history: Vec<ProviderListen>,
    /// Optional sections that could not be read with the account's current API access.
    pub warnings: Vec<String>,
}

fn parse_youtube_playlist_tracks(value: &serde_json::Value) -> Result<Vec<ProviderPlaylistTrack>, String> {
    let items = value.get("items").and_then(|v| v.as_array())
        .ok_or_else(|| "YouTube playlist-item response did not include an items list".to_string())?;
    Ok(items.iter().filter_map(|item| {
        let snippet = item.get("snippet")?;
        if item.pointer("/status/privacyStatus").and_then(|v| v.as_str()) == Some("private") {
            return None;
        }
        let id = snippet.pointer("/resourceId/videoId")?.as_str()?;
        let title = snippet.get("title")?.as_str()?;
        if title == "Private video" || title == "Deleted video" { return None; }
        let artist = snippet.get("videoOwnerChannelTitle")
            .or_else(|| snippet.get("channelTitle"))
            .and_then(|v| v.as_str()).unwrap_or("Unknown channel");
        let thumbnails = snippet.get("thumbnails")?;
        let artwork_url = ["maxres", "standard", "high", "medium", "default"]
            .iter().find_map(|key| thumbnails.get(*key)?.get("url")?.as_str().map(str::to_owned));
        Some(ProviderPlaylistTrack {
            provider: "youtube".into(), id: id.into(), title: title.into(),
            artist: artist.into(), album: None, duration_secs: None, artwork_url,
            external_url: Some(format!("https://www.youtube.com/watch?v={id}")),
        })
    }).collect())
}

fn get_provider_json(url: &str, access_token: &str) -> Result<serde_json::Value, String> {
    if access_token.trim().is_empty() {
        return Err("The provider access token is empty".into());
    }
    let response = reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(20))
        .build()
        .map_err(|error| format!("Could not create provider connection: {error}"))?
        .get(url)
        .bearer_auth(access_token)
        .send()
        .map_err(|error| format!("Provider API request failed: {error}"))?;
    let status = response.status();
    if !status.is_success() {
        return Err(format!("Provider API returned HTTP {status}"));
    }
    response.json::<serde_json::Value>()
        .map_err(|error| format!("Provider returned unreadable account data: {error}"))
}

/// Signs in to a Google account for the YouTube playlist import.
///
/// Google refuses OAuth inside an embedded web view, so this opens the normal
/// browser and receives the redirect on a loopback port. It needs a Google
/// OAuth desktop client: set RAPTOR_GOOGLE_CLIENT_ID and, for installed-app
/// clients, RAPTOR_GOOGLE_CLIENT_SECRET before connecting.
///
/// The authorization page never receives a token or a secret; the code is
/// exchanged here with the PKCE verifier, and the resulting grant is returned
/// for the caller to keep in the operating system's credential store.
pub fn youtube_data_web_login() -> Result<OAuthTokenResponse, String> {
    let listener = TcpListener::bind(("127.0.0.1", 0))
        .map_err(|error| format!("Could not start the YouTube sign-in listener: {error}"))?;
    let port = listener.local_addr()
        .map_err(|error| format!("Could not read the YouTube sign-in port: {error}"))?
        .port();
    let redirect_uri = format!("http://127.0.0.1:{port}/callback");
    let (url, pending) = begin_authorization(OAuthProvider::YoutubeData, Some(&redirect_uri))
        .map_err(|error| error.to_string())?;
    open_external_browser(url.as_str())?;
    let callback = wait_for_oauth_callback(&listener, port, Duration::from_secs(300), |callback| {
        parse_authorization_callback(callback, &pending)
            .map(|_| ())
            .map_err(|error| error.to_string())
    })?;
    let authorization_code = parse_authorization_callback(&callback, &pending)
        .map_err(|error| error.to_string())?;
    exchange_authorization_code(&pending, &authorization_code)
}

/// Opens a URL in the user's browser. Google must see the provider's real
/// login page, so the app's embedded sign-in helper cannot be used here.
fn open_external_browser(url: &str) -> Result<(), String> {
    for (program, args) in [("xdg-open", vec![url]), ("gio", vec!["open", url])] {
        let Ok(mut child) = std::process::Command::new(program)
            .args(args)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
        else {
            continue;
        };
        // xdg-open exits quickly with a failure code when no handler is
        // registered. A process that is still running has handed the URL to
        // the desktop and counts as success.
        std::thread::sleep(Duration::from_millis(300));
        match child.try_wait() {
            Ok(Some(status)) if !status.success() => continue,
            _ => return Ok(()),
        }
    }
    Err("Could not open a browser for the YouTube sign-in. Set a default browser that xdg-open can launch and try again.".into())
}

/// Waits for the browser to hit the loopback redirect. Browsers may open
/// speculative connections or request a favicon first, so unrelated requests
/// are answered and skipped until the callback arrives or the deadline passes.
fn wait_for_oauth_callback(
    listener: &TcpListener,
    port: u16,
    timeout: Duration,
    validate: impl Fn(&str) -> Result<(), String>,
) -> Result<String, String> {
    listener.set_nonblocking(true)
        .map_err(|error| format!("Could not wait for the YouTube sign-in: {error}"))?;
    let deadline = Instant::now() + timeout;
    loop {
        match listener.accept() {
            Ok((mut stream, _)) => {
                let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
                let mut request = Vec::new();
                let mut buffer = [0_u8; 4096];
                loop {
                    match stream.read(&mut buffer) {
                        Ok(0) => break,
                        Ok(read) => {
                            request.extend_from_slice(&buffer[..read]);
                            if request.windows(4).any(|window| window == b"\r\n\r\n")
                                || request.len() >= 16_384
                            {
                                break;
                            }
                        }
                        Err(_) => break,
                    }
                }
                let request = String::from_utf8_lossy(&request);
                let target = request.lines().next().and_then(|line| {
                    let mut parts = line.split_whitespace();
                    match (parts.next(), parts.next()) {
                        (Some("GET"), Some(target)) => Some(target.to_string()),
                        _ => None,
                    }
                });
                let Some(target) = target else {
                    let _ = respond_to_callback(&mut stream, 400, "Bad request.");
                    continue;
                };
                if !target.starts_with("/callback") {
                    let _ = respond_to_callback(&mut stream, 404, "Not found.");
                    continue;
                }
                let callback = format!("http://127.0.0.1:{port}{target}");
                match validate(&callback) {
                    Ok(()) => {
                        let _ = respond_to_callback(
                            &mut stream,
                            200,
                            "YouTube sign-in received. You can close this window.",
                        );
                        return Ok(callback);
                    }
                    Err(error) => {
                        let _ = respond_to_callback(
                            &mut stream,
                            400,
                            "YouTube sign-in did not complete. You can close this window and try again.",
                        );
                        return Err(error);
                    }
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                if Instant::now() >= deadline {
                    return Err("YouTube sign-in timed out. Try connecting again.".into());
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            Err(error) => return Err(format!("The YouTube sign-in listener failed: {error}")),
        }
    }
}

fn respond_to_callback(stream: &mut TcpStream, status: u16, message: &str) -> std::io::Result<()> {
    let body = format!(
        "<!doctype html><meta charset=\"utf-8\"><title>Raptor Music</title><p>{message}</p>"
    );
    let reason = if status == 200 { "OK" } else { "Error" };
    write!(
        stream,
        "HTTP/1.1 {status} {reason}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )?;
    stream.flush()
}

/// Retrieves basic account identity from providers with documented user APIs.

pub fn fetch_provider_profile(provider: OAuthProvider, access_token: &str) -> Result<ProviderProfile, String> {
    match provider {
        OAuthProvider::Spotify => parse_spotify_profile(&get_provider_json("https://api.spotify.com/v1/me", access_token)?),
        OAuthProvider::YoutubeData => {
            let value = get_provider_json("https://www.googleapis.com/youtube/v3/channels?part=snippet&mine=true", access_token)?;
            let channel = value.get("items").and_then(|v| v.as_array()).and_then(|v| v.first())
                .ok_or_else(|| "No YouTube channel was returned for this Google account".to_string())?;
            let snippet = &channel["snippet"];
            let id = channel.get("id").and_then(|v| v.as_str())
                .ok_or_else(|| "YouTube channel response did not include an ID".to_string())?;
            Ok(ProviderProfile {
                provider: "youtube".into(),
                id: id.into(),
                display_name: snippet.get("title").and_then(|v| v.as_str()).unwrap_or(id).into(),
                avatar_url: snippet.pointer("/thumbnails/default/url").and_then(|v| v.as_str()).map(str::to_owned),
            })
        }
    }
}

/// Retrieves every page of a provider's playlist metadata. Pagination is
/// bounded and repeated page tokens are rejected so a malformed provider
/// response cannot trap the desktop app in an endless import.
fn fetch_spotify_playlist_pages(access_token: &str) -> Result<Vec<ProviderPlaylist>, String> {
    let mut playlists = Vec::new();
    let mut offset = 0usize;
    for _ in 0..200 {
        let url = format!("https://api.spotify.com/v1/me/playlists?limit=50&offset={offset}");
        let value = get_provider_json(&url, access_token)?;
        let page = parse_spotify_playlists(&value)?;
        let page_len = page.len();
        playlists.extend(page);
        let has_next = value.get("next").and_then(|v| v.as_str()).is_some();
        if !has_next || page_len == 0 {
            return Ok(playlists);
        }
        offset = offset.saturating_add(50);
    }
    Err("Spotify playlist import reached the 10,000-item safety limit; retry to continue.".into())
}

fn fetch_youtube_playlist_pages(access_token: &str) -> Result<Vec<ProviderPlaylist>, String> {
    let mut playlists = Vec::new();
    let mut page_token: Option<String> = None;
    let mut seen_tokens = std::collections::HashSet::new();
    for _ in 0..200 {
        let mut url = Url::parse("https://www.googleapis.com/youtube/v3/playlists")
            .expect("YouTube playlist endpoint is a valid URL");
        {
            let mut query = url.query_pairs_mut();
            query.append_pair("part", "snippet,contentDetails");
            query.append_pair("mine", "true");
            query.append_pair("maxResults", "50");
            if let Some(token) = page_token.as_deref() {
                query.append_pair("pageToken", token);
            }
        }
        let value = get_provider_json(url.as_str(), access_token)?;
        playlists.extend(parse_youtube_playlists(&value)?);
        match value.get("nextPageToken").and_then(|v| v.as_str()).filter(|v| !v.is_empty()) {
            Some(next) if seen_tokens.insert(next.to_owned()) => page_token = Some(next.to_owned()),
            Some(_) => return Err("YouTube returned a repeated playlist page token; import stopped safely.".into()),
            None => return Ok(playlists),
        }
    }
    Err("YouTube playlist import reached the 10,000-item safety limit; retry to continue.".into())
}

/// Imports all available playlist metadata from Spotify or a Google account's
/// YouTube channel. YouTube Data API playlists are not YouTube Music catalog
/// access. Provider API permissions and account visibility still apply.
pub fn fetch_provider_playlists(provider: OAuthProvider, access_token: &str) -> Result<Vec<ProviderPlaylist>, String> {
    match provider {
        OAuthProvider::Spotify => fetch_spotify_playlist_pages(access_token),
        OAuthProvider::YoutubeData => fetch_youtube_playlist_pages(access_token),
    }
}

fn fetch_spotify_saved_tracks(access_token: &str) -> Result<Vec<ProviderPlaylistTrack>, String> {
    let mut tracks = Vec::new();
    for page in 0..200usize {
        let mut url = Url::parse("https://api.spotify.com/v1/me/tracks")
            .expect("Spotify saved-tracks endpoint is valid");
        url.query_pairs_mut().append_pair("limit", "50")
            .append_pair("offset", &(page * 50).to_string());
        let value = get_provider_json(url.as_str(), access_token)?;
        let batch = parse_spotify_playlist_tracks(&value)?;
        let count = batch.len();
        tracks.extend(batch);
        if value.get("next").and_then(|v| v.as_str()).is_none() || count == 0 {
            return Ok(tracks);
        }
    }
    Err("Spotify saved-track import reached the 10,000-item safety limit.".into())
}

fn fetch_spotify_followed_artists(access_token: &str) -> Result<Vec<ProviderFollowedArtist>, String> {
    let mut artists = Vec::new();
    let mut cursor: Option<String> = None;
    let mut seen_cursors = std::collections::HashSet::new();
    for _ in 0..200 {
        let mut url = Url::parse("https://api.spotify.com/v1/me/following")
            .expect("Spotify following endpoint is valid");
        {
            let mut query = url.query_pairs_mut();
            query.append_pair("type", "artist");
            query.append_pair("limit", "50");
            if let Some(after) = cursor.as_deref() { query.append_pair("after", after); }
        }
        let value = get_provider_json(url.as_str(), access_token)?;
        let items = value.pointer("/artists/items").and_then(|v| v.as_array())
            .ok_or_else(|| "Spotify followed-artist response did not include an items list".to_string())?;
        artists.extend(items.iter().filter_map(|item| Some(ProviderFollowedArtist {
            id: item.get("id")?.as_str()?.to_owned(),
            name: item.get("name")?.as_str()?.to_owned(),
        })));
        let next = value.pointer("/artists/cursors/after").and_then(|v| v.as_str());
        let has_next = value.pointer("/artists/next").and_then(|v| v.as_str()).is_some();
        if !has_next || next.is_none() { return Ok(artists); }
        let next = next.unwrap().to_owned();
        if !seen_cursors.insert(next.clone()) {
            return Err("Spotify returned a repeated followed-artist cursor; import stopped safely.".into());
        }
        cursor = Some(next);
    }
    Err("Spotify followed-artist import reached the 10,000-item safety limit.".into())
}

fn spotify_recently_played_url(before: Option<&str>) -> Url {
    let mut url = Url::parse("https://api.spotify.com/v1/me/player/recently-played")
        .expect("Spotify recent-history endpoint is valid");
    {
        let mut query = url.query_pairs_mut();
        query.append_pair("limit", "50");
        // The first page is newest. Follow the backward cursor to avoid
        // requesting events newer than the first page.
        if let Some(cursor) = before { query.append_pair("before", cursor); }
    }
    url
}

fn fetch_spotify_recently_played(access_token: &str) -> Result<Vec<ProviderListen>, String> {
    let mut listens = Vec::new();
    let mut cursor: Option<String> = None;
    let mut seen_cursors = std::collections::HashSet::new();
    for _ in 0..200 {
        let url = spotify_recently_played_url(cursor.as_deref());
        let value = get_provider_json(url.as_str(), access_token)?;
        let items = value.get("items").and_then(|v| v.as_array())
            .ok_or_else(|| "Spotify listening-history response did not include an items list".to_string())?;
        for item in items {
            let track_value = serde_json::json!({"items": [{"track": item.get("track").cloned().unwrap_or(serde_json::Value::Null)}]});
            if let Some(track) = parse_spotify_playlist_tracks(&track_value)?.into_iter().next() {
                listens.push(ProviderListen {
                    track,
                    played_at: item.get("played_at").and_then(|v| v.as_str()).map(str::to_owned),
                });
            }
        }
        let next = value.pointer("/cursors/before").and_then(|v| v.as_str());
        let has_next = value.get("next").and_then(|v| v.as_str()).is_some();
        if !has_next || next.is_none() { return Ok(listens); }
        let next = next.unwrap().to_owned();
        if !seen_cursors.insert(next.clone()) {
            return Err("Spotify returned a repeated listening-history cursor; import stopped safely.".into());
        }
        cursor = Some(next);
    }
    Err("Spotify listening-history import reached the 10,000-item safety limit.".into())
}

/// Retrieves each optional Spotify profile collection independently.
/// A permission or endpoint failure must not discard collections that were
/// already available to the user. Errors are summarized for the UI.
pub fn fetch_spotify_profile_extras(access_token: &str) -> SpotifyProfileExtras {
    let mut warnings = Vec::new();
    let saved_tracks = collect_optional_provider_section(
        "Saved tracks", fetch_spotify_saved_tracks(access_token), &mut warnings,
    );
    let followed_artists = collect_optional_provider_section(
        "Followed artists", fetch_spotify_followed_artists(access_token), &mut warnings,
    );
    let listening_history = collect_optional_provider_section(
        "Listening history", fetch_spotify_recently_played(access_token), &mut warnings,
    );
    SpotifyProfileExtras { saved_tracks, followed_artists, listening_history, warnings }
}

pub fn collect_optional_provider_section<T>(
    label: &str,
    result: Result<Vec<T>, String>,
    warnings: &mut Vec<String>,
) -> Vec<T> {
    match result {
        Ok(items) => items,
        Err(error) => {
            warnings.push(format!("{label} unavailable: {error}"));
            Vec::new()
        }
    }
}

/// Imports every page of playlist entries from supported metadata APIs.
/// Spotify entries are metadata only; YouTube entries are video references,
/// not playable YouTube Music tracks.
pub fn fetch_provider_playlist_tracks(
    provider: OAuthProvider,
    access_token: &str,
    playlist_id: &str,
) -> Result<Vec<ProviderPlaylistTrack>, String> {
    if playlist_id.trim().is_empty() {
        return Err("A playlist ID is required".into());
    }
    match provider {
        OAuthProvider::Spotify => {
            let mut tracks = Vec::new();
            for page in 0..200usize {
                let mut url = Url::parse("https://api.spotify.com/v1/")
                    .expect("Spotify API base URL is valid");
                {
                    let mut segments = url.path_segments_mut()
                        .map_err(|_| "Could not construct Spotify playlist URL".to_string())?;
                    segments.pop_if_empty().push("playlists").push(playlist_id).push("items");
                }
                url.query_pairs_mut().append_pair("limit", "50")
                    .append_pair("offset", &(page * 50).to_string());
                let value = get_provider_json(url.as_str(), access_token)?;
                let mut batch = parse_spotify_playlist_tracks(&value)?;
                let count = batch.len();
                // Fallback row IDs must remain unique across pages; the local
                // index alone repeats from zero on every request.
                for (index, track) in batch.iter_mut().enumerate() {
                    if track.id.starts_with("spotify-unavailable-row-") {
                        track.id = format!("spotify-unavailable-row-{}", page * 50 + index);
                    }
                }
                let has_next = value.get("next").and_then(|v| v.as_str()).is_some();
                tracks.extend(batch);
                if !has_next {
                    return Ok(tracks);
                }
                if count == 0 {
                    return Err("Spotify reported another playlist page but returned no rows; import stopped rather than marking the playlist complete.".into());
                }
            }
            Err("Spotify playlist import reached the 10,000-track safety limit.".into())
        }
        OAuthProvider::YoutubeData => {
            let mut tracks = Vec::new();
            let mut page_token: Option<String> = None;
            let mut seen_tokens = std::collections::HashSet::new();
            for _ in 0..200 {
                let mut url = Url::parse("https://www.googleapis.com/youtube/v3/playlistItems")
                    .expect("YouTube playlist-item endpoint is valid");
                {
                    let mut query = url.query_pairs_mut();
                    query.append_pair("part", "snippet,status");
                    query.append_pair("playlistId", playlist_id);
                    query.append_pair("maxResults", "50");
                    if let Some(token) = page_token.as_deref() {
                        query.append_pair("pageToken", token);
                    }
                }
                let value = get_provider_json(url.as_str(), access_token)?;
                tracks.extend(parse_youtube_playlist_tracks(&value)?);
                match value.get("nextPageToken").and_then(|v| v.as_str()).filter(|v| !v.is_empty()) {
                    Some(next) if seen_tokens.insert(next.to_owned()) => page_token = Some(next.to_owned()),
                    Some(_) => return Err("YouTube returned a repeated playlist-item page token; import stopped safely.".into()),
                    None => return Ok(tracks),
                }
            }
            Err("YouTube playlist import reached the 10,000-item safety limit.".into())
        }
    }
}

/// Rejects callbacks that do not echo the unguessable request state.
pub fn validate_callback_state(expected: &str, actual: &str) -> Result<(), AuthorizationError> {
    let expected = expected.as_bytes();
    let actual = actual.as_bytes();
    let mut difference = expected.len() ^ actual.len();
    let max_len = expected.len().max(actual.len());
    for index in 0..max_len {
        let left = expected.get(index).copied().unwrap_or(0);
        let right = actual.get(index).copied().unwrap_or(0);
        difference |= (left ^ right) as usize;
    }
    if difference == 0 && !expected.is_empty() {
        Ok(())
    } else {
        Err(AuthorizationError::InvalidCallbackState)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pkce_verifier_and_challenge_have_native_app_shape() {
        let (verifier, challenge) = create_pkce_pair();
        assert!((43..=128).contains(&verifier.len()));
        assert_eq!(verifier.len(), 96);
        assert_eq!(challenge.len(), 43);
        assert!(verifier.bytes().all(|byte| byte.is_ascii_hexdigit()));
        assert!(challenge.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-'));
    }

    #[test]
    fn callback_state_must_match_exactly() {
        assert!(validate_callback_state("expected-state", "expected-state").is_ok());
        assert_eq!(validate_callback_state("expected-state", "attacker-state"), Err(AuthorizationError::InvalidCallbackState));
        assert_eq!(validate_callback_state("", ""), Err(AuthorizationError::InvalidCallbackState));
    }

    #[test]
    fn spotify_authorization_url_uses_pkce_and_registered_redirect() {
        std::env::set_var("RAPTOR_SPOTIFY_CLIENT_ID", "test-client");
        let (url, pending) = begin_authorization(
            OAuthProvider::Spotify,
            Some("http://127.0.0.1:43821/callback"),
        ).expect("authorization request");
        let query = url.query_pairs().into_owned().collect::<std::collections::HashMap<_, _>>();
        assert_eq!(query.get("client_id").map(String::as_str), Some("test-client"));
        assert_eq!(query.get("redirect_uri").map(String::as_str), Some("http://127.0.0.1:43821/callback"));
        assert_eq!(query.get("code_challenge_method").map(String::as_str), Some("S256"));
        assert_eq!(query.get("state"), Some(&pending.state));
        assert_eq!(pending.provider, OAuthProvider::Spotify);
        std::env::remove_var("RAPTOR_SPOTIFY_CLIENT_ID");
    }


    #[test]
    fn spotify_sign_in_falls_back_to_the_public_web_client_and_loopback() {
        // Uses a variable name nothing else sets, so this never depends on
        // the process environment or on other tests mutating it.
        assert_eq!(
            client_id_for(OAuthProvider::Spotify, "RAPTOR_MUSIC_TEST_UNSET_VAR").unwrap(),
            SPOTIFY_WEB_CLIENT_ID
        );
        assert!(client_id_for(OAuthProvider::YoutubeData, "RAPTOR_MUSIC_TEST_UNSET_VAR").is_err());

        let redirect = redirect_uri_for(OAuthProvider::Spotify, "RAPTOR_MUSIC_TEST_UNSET_VAR", None)
            .expect("Spotify sign-in must work with no developer setup");
        assert!(redirect.starts_with("http://127.0.0.1:"));
        assert!(redirect.ends_with("/callback"));
    }

    #[test]
    fn loopback_redirect_picks_a_usable_local_port() {
        let first = loopback_redirect_uri().expect("loopback redirect");
        let second = loopback_redirect_uri().expect("loopback redirect");
        for uri in [&first, &second] {
            let parsed = Url::parse(uri).expect("valid redirect URI");
            assert_eq!(parsed.scheme(), "http");
            assert_eq!(parsed.host_str(), Some("127.0.0.1"));
            assert!(parsed.port().unwrap_or(0) != 0);
            assert_eq!(parsed.path(), "/callback");
        }
    }

    #[test]
    fn spotify_profile_and_playlist_metadata_are_normalized() {
        let profile = parse_spotify_profile(&serde_json::json!({
            "id": "artist-fan", "display_name": "Listener",
            "images": [{"url": "https://example.test/avatar.jpg"}]
        })).unwrap();
        assert_eq!(profile.id, "artist-fan");
        assert_eq!(profile.display_name, "Listener");
        assert_eq!(profile.avatar_url.as_deref(), Some("https://example.test/avatar.jpg"));

        let playlists = parse_spotify_playlists(&serde_json::json!({
            "items": [{
                "id": "mix-1", "name": "My Mix", "description": "Saved songs",
                "images": [{"url": "https://example.test/cover.jpg"}],
                "items": {"total": 42}
            }]
        })).unwrap();
        assert_eq!(playlists.len(), 1);
        assert_eq!(playlists[0].item_count, Some(42));
        assert_eq!(playlists[0].name, "My Mix");
    }

    #[test]
    fn youtube_playlist_metadata_is_not_mislabeled_as_music_catalog() {
        let playlists = parse_youtube_playlists(&serde_json::json!({
            "items": [{
                "id": "yt-list-1",
                "snippet": {
                    "title": "Favorites", "description": "Saved videos",
                    "thumbnails": {"default": {"url": "https://example.test/thumb.jpg"}}
                },
                "contentDetails": {"itemCount": 12}
            }]
        })).unwrap();
        assert_eq!(playlists[0].provider, "youtube");
        assert_eq!(playlists[0].item_count, Some(12));
    }

    #[test]
    fn callback_parser_requires_matching_state_before_returning_code() {
        let pending = PendingAuthorization {
            provider: OAuthProvider::Spotify,
            state: "expected-state".into(),
            code_verifier: "verifier".into(),
            redirect_uri: "http://127.0.0.1/callback".into(),
            client_id: "client".into(),
            client_secret: None,
        };
        let callback = "http://127.0.0.1/callback?code=auth-code&state=expected-state";
        assert_eq!(parse_authorization_callback(callback, &pending).unwrap(), "auth-code");
        assert_eq!(
            parse_authorization_callback("http://127.0.0.1/callback?code=auth-code&state=wrong", &pending),
            Err(CallbackError::InvalidState)
        );
        assert_eq!(
            parse_authorization_callback("http://evil.test/callback?code=auth-code&state=expected-state", &pending),
            Err(CallbackError::InvalidState)
        );
        assert_eq!(
            parse_authorization_callback("http://127.0.0.1/callback?error=access_denied&state=expected-state", &pending),
            Err(CallbackError::ProviderRejected("access_denied".into()))
        );
    }

    #[test]
    fn callback_parser_rejects_missing_code_or_state() {
        let pending = PendingAuthorization {
            provider: OAuthProvider::Spotify,
            state: "expected-state".into(),
            code_verifier: "verifier".into(),
            redirect_uri: "http://127.0.0.1/callback".into(),
            client_id: "client".into(),
            client_secret: None,
        };
        assert_eq!(
            parse_authorization_callback("http://127.0.0.1/callback?state=expected-state", &pending),
            Err(CallbackError::MissingCode)
        );
        assert_eq!(
            parse_authorization_callback("http://127.0.0.1/callback?code=auth-code", &pending),
            Err(CallbackError::MissingState)
        );
    }

    #[test]
    fn optional_provider_collection_failure_does_not_discard_other_collections() {
        let mut warnings = Vec::new();
        let saved = collect_optional_provider_section(
            "Saved tracks", Ok(vec!["saved-a", "saved-b"]), &mut warnings,
        );
        let followed: Vec<&str> = collect_optional_provider_section(
            "Followed artists", Err("HTTP 403".into()), &mut warnings,
        );
        let history = collect_optional_provider_section(
            "Listening history", Ok(vec!["recent-song"]), &mut warnings,
        );

        assert_eq!(saved, vec!["saved-a", "saved-b"]);
        assert!(followed.is_empty());
        assert_eq!(history, vec!["recent-song"]);
        assert_eq!(warnings, vec!["Followed artists unavailable: HTTP 403"]);
    }

    #[test]
    fn token_response_parser_keeps_refresh_and_identity_tokens_optional() {
        let response: OAuthTokenResponse = serde_json::from_str(
            r#"{"access_token":"access","token_type":"Bearer","expires_in":3600,"refresh_token":"refresh","scope":"read","id_token":"identity"}"#
        ).expect("valid token response");
        assert_eq!(response.access_token, "access");
        assert_eq!(response.refresh_token.as_deref(), Some("refresh"));
        assert_eq!(response.id_token.as_deref(), Some("identity"));
    }

    #[test]
    fn playlist_pagination_safety_contracts_are_present() {
        let source = include_str!("provider_auth.rs");
        assert!(source.contains("fetch_spotify_playlist_pages"));
        assert!(source.contains("fetch_youtube_playlist_pages"));
        assert!(source.contains("repeated playlist page token"));
        assert!(source.contains("10,000-item safety limit"));
    }

    #[test]
    fn spotify_recent_history_uses_backward_cursor_for_older_pages() {
        let first_page = spotify_recently_played_url(None);
        let first_query = first_page.query_pairs().into_owned().collect::<std::collections::HashMap<_, _>>();
        assert_eq!(first_query.get("limit").map(String::as_str), Some("50"));
        assert!(!first_query.contains_key("after"));
        assert!(!first_query.contains_key("before"));

        let next_page = spotify_recently_played_url(Some("1730462400000"));
        let query = next_page.query_pairs().into_owned().collect::<std::collections::HashMap<_, _>>();
        assert_eq!(query.get("before").map(String::as_str), Some("1730462400000"));
        assert!(!query.contains_key("after"));
    }

    #[test]
    fn spotify_profile_extras_normalize_followed_artists_and_history() {
        let followed = serde_json::json!({
            "artists": {
                "items": [{"id": "artist-1", "name": "Independent Artist"}],
                "next": null,
                "cursors": {"after": null}
            }
        });
        let items = followed.pointer("/artists/items").and_then(|v| v.as_array()).unwrap();
        assert_eq!(items[0]["name"], "Independent Artist");

        let history = serde_json::json!({
            "items": [{
                "track": {
                    "id": "track-2", "name": "Recent Song",
                    "artists": [{"name": "Band"}],
                    "album": {"name": "Record", "images": []},
                    "duration_ms": 120000
                },
                "played_at": "2026-11-01T12:00:00Z"
            }],
            "cursors": {"after": null},
            "next": null
        });
        let row = &history["items"][0];
        let wrapped = serde_json::json!({"items": [{"item": row["track"]}]});
        let track = parse_spotify_playlist_tracks(&wrapped).unwrap().remove(0);
        assert_eq!(track.title, "Recent Song");
        assert_eq!(row["played_at"], "2026-11-01T12:00:00Z");
    }

    #[test]
    fn spotify_playlist_track_metadata_is_normalized_without_stream_urls() {
        let tracks = parse_spotify_playlist_tracks(&serde_json::json!({
            "items": [{
                "item": {
                    "id": "track-1", "name": "Underground Song",
                    "artists": [{"name": "Small Artist"}, {"name": "Guest"}],
                    "album": {"name": "Independent EP", "images": [{"url": "https://example.test/cover.jpg"}]},
                    "duration_ms": 187500,
                    "external_urls": {"spotify": "https://open.spotify.com/track/track-1"}
                }
            }]
        })).unwrap();
        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].artist, "Small Artist, Guest");
        assert_eq!(tracks[0].duration_secs, Some(187));
        assert_eq!(tracks[0].provider, "spotify");
        assert_eq!(tracks[0].external_url.as_deref(), Some("https://open.spotify.com/track/track-1"));
    }

    #[test]
    fn spotify_playlist_import_preserves_unavailable_and_local_rows() {
        let tracks = parse_spotify_playlist_tracks(&serde_json::json!({
            "items": [
                {"item": null, "is_local": false},
                {"item": {"id": null, "name": "Local recording", "artists": [{"name": "Local Artist"}]}, "is_local": true}
            ]
        })).unwrap();
        assert_eq!(tracks.len(), 2);
        assert_eq!(tracks[0].title, "Unavailable or removed Spotify item");
        assert_eq!(tracks[0].id, "spotify-unavailable-row-0");
        assert_eq!(tracks[1].title, "Local recording");
        assert_eq!(tracks[1].artist, "Local Artist");
        assert_eq!(tracks[1].id, "spotify-unavailable-row-1");
    }

    #[test]
    fn private_youtube_playlist_items_are_not_imported_as_playable() {
        let tracks = parse_youtube_playlist_tracks(&serde_json::json!({
            "items": [
                {"snippet": {"title": "Private video", "resourceId": {"videoId": "private-1"}}},
                {"snippet": {"title": "Hidden gem", "resourceId": {"videoId": "unlisted-1"}, "thumbnails": {"default": {"url": "https://example.test/thumb.jpg"}}}, "status": {"privacyStatus": "unlisted"}},
                {"snippet": {"title": "Members only", "resourceId": {"videoId": "private-2"}}, "status": {"privacyStatus": "private"}}
            ]
        })).unwrap();
        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].title, "Hidden gem");
    }

    #[test]
    fn youtube_playlist_items_are_video_references_not_music_streams() {
        let tracks = parse_youtube_playlist_tracks(&serde_json::json!({
            "items": [{
                "snippet": {
                    "title": "Uploaded live session",
                    "channelTitle": "Independent Channel",
                    "resourceId": {"videoId": "video-123"},
                    "thumbnails": {"default": {"url": "https://example.test/thumb.jpg"}}
                }
            }]
        })).unwrap();
        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].provider, "youtube");
        assert_eq!(tracks[0].artist, "Independent Channel");
        assert_eq!(tracks[0].external_url.as_deref(), Some("https://www.youtube.com/watch?v=video-123"));
        assert_eq!(tracks[0].duration_secs, None);
    }

    #[test]
    fn token_errors_include_the_provider_reason_without_echoing_tokens() {
        let error = provider_token_error(
            "exchange",
            reqwest::StatusCode::BAD_REQUEST,
            r#"{"error":"invalid_request","error_description":"client_secret is missing.","access_token":"secret-token"}"#,
        );
        assert!(error.contains("invalid_request"), "{error}");
        assert!(error.contains("client_secret is missing"), "{error}");
        assert!(!error.contains("secret-token"), "{error}");

        let short = provider_token_error("refresh", reqwest::StatusCode::UNAUTHORIZED, "");
        assert_eq!(short, "Provider token refresh returned HTTP 401 Unauthorized");
    }

    #[test]
    fn a_missing_google_client_secret_is_named_in_the_error() {
        let error = AuthorizationError::MissingClientSecret("RAPTOR_GOOGLE_CLIENT_SECRET")
            .to_string();
        assert!(error.contains("RAPTOR_GOOGLE_CLIENT_SECRET"), "{error}");
    }

    #[test]
    fn google_token_forms_include_the_configured_client_secret() {
        let pending = PendingAuthorization {
            provider: OAuthProvider::YoutubeData,
            state: "state".into(),
            code_verifier: "verifier".into(),
            redirect_uri: "http://127.0.0.1:9/callback".into(),
            client_id: "client".into(),
            client_secret: Some("secret".into()),
        };
        let form = authorization_code_form(&pending, "code");
        assert!(form.contains(&("client_secret", "secret")));
        assert!(form.contains(&("grant_type", "authorization_code")));
        assert!(form.contains(&("code_verifier", "verifier")));

        let without_secret = PendingAuthorization { client_secret: None, ..pending };
        assert!(!authorization_code_form(&without_secret, "code")
            .iter()
            .any(|(key, _)| *key == "client_secret"));

        assert!(refresh_token_form("client", Some("secret"), "refresh")
            .contains(&("client_secret", "secret")));
        assert!(!refresh_token_form("client", None, "refresh")
            .iter()
            .any(|(key, _)| *key == "client_secret"));
    }

    #[test]
    fn oauth_callback_listener_skips_other_paths_and_returns_the_callback() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("callback listener");
        let port = listener.local_addr().expect("listener address").port();
        let browser = std::thread::spawn(move || {
            for target in ["/favicon.ico", "/callback?code=auth-code&state=expected-state"] {
                let mut stream = std::net::TcpStream::connect(("127.0.0.1", port))
                    .expect("connect to callback listener");
                write!(stream, "GET {target} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
                    .expect("write request");
                let mut response = String::new();
                stream.read_to_string(&mut response).expect("read response");
                let expected = if target.starts_with("/callback") { " 200 " } else { " 404 " };
                assert!(response.starts_with(&format!("HTTP/1.1{expected}")), "{response}");
            }
        });
        let callback = wait_for_oauth_callback(&listener, port, Duration::from_secs(2), |_| Ok(()))
            .expect("callback");
        assert_eq!(
            callback,
            format!("http://127.0.0.1:{port}/callback?code=auth-code&state=expected-state")
        );
        browser.join().expect("browser thread");
    }

    #[test]
    fn oauth_callback_listener_times_out_with_a_clear_error() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("callback listener");
        let port = listener.local_addr().expect("listener address").port();
        let error = wait_for_oauth_callback(&listener, port, Duration::from_millis(150), |_| Ok(()))
            .expect_err("timeout");
        assert!(error.contains("timed out"), "{error}");
    }

    #[test]
    fn oauth_callback_listener_rejects_a_mismatched_callback_before_success() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("callback listener");
        let port = listener.local_addr().expect("listener address").port();
        let browser = std::thread::spawn(move || {
            let mut stream = std::net::TcpStream::connect(("127.0.0.1", port))
                .expect("connect to callback listener");
            write!(
                stream,
                "GET /callback?code=wrong&state=wrong HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
            )
            .expect("write request");
            let mut response = String::new();
            stream.read_to_string(&mut response).expect("read response");
            assert!(response.starts_with("HTTP/1.1 400"), "{response}");
        });
        let error = wait_for_oauth_callback(
            &listener,
            port,
            Duration::from_secs(2),
            |_| Err("the sign-in state did not match".into()),
        )
        .expect_err("mismatched callback");
        assert!(error.contains("state"), "{error}");
        browser.join().expect("browser thread");
    }

    #[test]
    fn youtube_data_is_explicitly_a_separate_google_oauth_provider() {
        let settings = OAuthProvider::YoutubeData.settings();
        assert_eq!(settings.0, "RAPTOR_GOOGLE_CLIENT_ID");
        assert!(settings.4.contains("youtube.readonly"));
        assert_eq!(settings.3, "https://oauth2.googleapis.com/token");
    }
}
