//! YouTube Music library import from a signed-in web session.
//!
//! YouTube Music has no public, keyless account API. The desktop app signs
//! the listener in through YouTube Music's own page in an embedded webview
//! (see `web_signin`), saves the resulting cookies, and this module uses
//! those cookies exactly as the web player does. No Google developer app,
//! client ID or developer token is involved.
//!
//! The cookies are bearer credentials. They are only ever placed in the
//! outgoing `Cookie` header; no error message, log line or returned type
//! contains them.

use serde_json::Value;
use std::collections::HashSet;
use std::fmt::Write as _;
use std::io::Read;
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// The web-player API key. This is the public key the YouTube Music web
/// page itself sends; it identifies the endpoint, not the listener.
const WEB_REMIX_KEY: &str = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8";
const BROWSE_ENDPOINT: &str = "https://music.youtube.com/youtubei/v1/browse";
const CLIENT_VERSION: &str = "1.20241203.01.00";
const MAX_RESPONSE_BYTES: u64 = 4 * 1024 * 1024;
const MAX_PLAYLISTS: usize = 40;
const MAX_PLAYLIST_TRACKS: usize = 500;
const MAX_TOTAL_PLAYLIST_TRACKS: usize = 10_000;
const MAX_LIKED_TRACKS: usize = 5_000;
const MAX_CONTINUATIONS: usize = 20;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(20);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct YtMusicTrack {
    pub video_id: String,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_secs: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct YtMusicPlaylist {
    pub id: String,
    pub name: String,
    pub track_count: Option<u64>,
    pub tracks: Vec<YtMusicTrack>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct YtMusicLibrary {
    pub account_name: Option<String>,
    pub playlists: Vec<YtMusicPlaylist>,
    pub liked_songs: Vec<YtMusicTrack>,
}

/// Reads a Netscape cookie file and returns the Cookie header for YouTube
/// Music. The file must contain a signed-in Google session: a SAPISID-class
/// cookie and a SID-class cookie. Values are never echoed in errors.
pub fn cookie_header_from_file(path: &Path) -> Result<String, String> {
    let raw = std::fs::read_to_string(path).map_err(|_| {
        "Could not read the saved YouTube Music session. Sign in again.".to_string()
    })?;
    let cookies = parse_netscape_cookies(&raw)?;
    let mut header = String::new();
    for cookie in &cookies {
        if cookie.name.is_empty() || cookie.value.is_empty() {
            continue;
        }
        if cookie
            .name
            .chars()
            .any(|ch| ch.is_control() || ch == ' ' || ch == ';' || ch == ',')
            || cookie
                .value
                .chars()
                .any(|ch| ch.is_control() || ch == ' ' || ch == ';' || ch == ',')
        {
            return Err(
                "The saved YouTube Music session contains an invalid cookie. Sign in again.".into(),
            );
        }
        if !header.is_empty() {
            header.push_str("; ");
        }
        let _ = write!(header, "{}={}", cookie.name, cookie.value);
    }

    let names = cookies
        .iter()
        .map(|cookie| cookie.name.as_str())
        .collect::<HashSet<_>>();
    let has_sapisid = names.contains("SAPISID") || names.contains("__Secure-3PAPISID");
    let has_sid = names.contains("SID")
        || names.contains("__Secure-1PSID")
        || names.contains("__Secure-3PSID");
    if !has_sapisid || !has_sid {
        return Err("The saved YouTube Music session is not signed in. Sign in again.".into());
    }
    Ok(header)
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct NetscapeCookie {
    name: String,
    value: String,
}

/// Parses the subset of the Netscape cookie format the desktop app writes.
/// `#HttpOnly_` lines are real cookies, not comments.
fn parse_netscape_cookies(raw: &str) -> Result<Vec<NetscapeCookie>, String> {
    let mut cookies = Vec::new();
    for original in raw.lines() {
        let line = original.strip_prefix("#HttpOnly_").unwrap_or(original);
        if line.trim().is_empty() || (line.starts_with('#') && original == line) {
            continue;
        }
        let mut fields = line.splitn(7, '\t');
        let domain = fields
            .next()
            .unwrap_or_default()
            .trim()
            .to_ascii_lowercase();
        let _include_subdomains = fields.next();
        let _path = fields.next();
        let _secure = fields.next();
        let _expires = fields.next();
        let name = fields.next().unwrap_or_default().trim();
        let value = fields.next().unwrap_or_default().trim();
        if name.is_empty() || value.is_empty() {
            continue;
        }
        let bare = domain.trim_start_matches('.');
        let on_google = bare == "youtube.com"
            || bare.ends_with(".youtube.com")
            || bare == "google.com"
            || bare.ends_with(".google.com");
        if !on_google {
            continue;
        }
        cookies.push(NetscapeCookie {
            name: name.to_string(),
            value: value.to_string(),
        });
    }
    if cookies.is_empty() {
        return Err("The saved YouTube Music session has no usable cookies. Sign in again.".into());
    }
    Ok(cookies)
}

/// The Google web API request signature. The timestamp is in seconds and the
/// digest is over `"<timestamp> <SAPISID>"`, lowercase hex.
fn sapisid_hash(sapisid: &str, timestamp: u64) -> String {
    let input = format!("{timestamp} {sapisid}");
    format!("SAPISIDHASH {timestamp}_{}", hex(&sha1(input.as_bytes())))
}

fn sapisid_from_cookie_header(header: &str) -> Result<&str, String> {
    let mut fallback = None;
    for pair in header.split(';') {
        let pair = pair.trim();
        if let Some(value) = pair.strip_prefix("SAPISID=") {
            if !value.is_empty() {
                return Ok(value);
            }
        }
        if let Some(value) = pair.strip_prefix("__Secure-3PAPISID=") {
            if !value.is_empty() {
                fallback = Some(value);
            }
        }
    }
    fallback.ok_or_else(|| {
        "The saved YouTube Music session is missing its sign-in cookie. Sign in again.".to_string()
    })
}

fn youtube_music_client() -> Result<reqwest::blocking::Client, String> {
    reqwest::blocking::Client::builder()
        .user_agent(
            "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 \
             (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
        )
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(8))
        .timeout(REQUEST_TIMEOUT)
        .build()
        .map_err(|error| format!("Could not prepare the YouTube Music connection: {error}"))
}

fn browse(
    client: &reqwest::blocking::Client,
    cookie_header: &str,
    authorization: &str,
    body: &Value,
) -> Result<Value, String> {
    let mut response = client
        .post(BROWSE_ENDPOINT)
        .query(&[("key", WEB_REMIX_KEY), ("prettyPrint", "false")])
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .header(reqwest::header::ACCEPT, "application/json")
        .header(reqwest::header::ORIGIN, "https://music.youtube.com")
        .header(reqwest::header::REFERER, "https://music.youtube.com/")
        .header("Authorization", authorization)
        .header("X-Goog-AuthUser", "0")
        .header("X-Origin", "https://music.youtube.com")
        .header(reqwest::header::COOKIE, cookie_header)
        .json(body)
        .send()
        .map_err(|error| format!("YouTube Music request failed: {error}"))?;

    let status = response.status();
    if status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::FORBIDDEN {
        return Err(
            "YouTube Music rejected the saved session. Sign in again to refresh it.".to_string(),
        );
    }
    if !status.is_success() {
        return Err(format!("YouTube Music returned HTTP {status}"));
    }

    let mut bytes = Vec::new();
    response
        .by_ref()
        .take(MAX_RESPONSE_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|error| format!("YouTube Music response could not be read: {error}"))?;
    if bytes.len() as u64 > MAX_RESPONSE_BYTES {
        return Err("YouTube Music returned an oversized response".into());
    }
    serde_json::from_slice(&bytes)
        .map_err(|_| "YouTube Music returned an unreadable response".to_string())
}

fn request_context() -> Value {
    serde_json::json!({
        "client": {
            "clientName": "WEB_REMIX",
            "clientVersion": CLIENT_VERSION,
            "hl": "en",
            "gl": "US"
        }
    })
}

fn browse_body(browse_id: &str) -> Value {
    serde_json::json!({
        "context": request_context(),
        "browseId": browse_id
    })
}

fn continuation_body(token: &str) -> Value {
    serde_json::json!({
        "context": request_context(),
        "continuation": token
    })
}

/// Imports the signed-in account's playlists and liked songs. Playlist
/// failures are skipped rather than failing the whole import; a missing or
/// expired session fails before any data is claimed.
pub fn fetch_library(cookie_file: &Path) -> Result<YtMusicLibrary, String> {
    let cookie_header = cookie_header_from_file(cookie_file)?;
    let sapisid = sapisid_from_cookie_header(&cookie_header)?;
    let authorization = sapisid_hash(sapisid, now_unix());
    let client = youtube_music_client()?;

    let library_payload = browse(
        &client,
        &cookie_header,
        &authorization,
        &browse_body("FEmusic_liked_playlists"),
    )?;
    let mut account_name = find_account_name(&library_payload);
    let mut playlists = parse_library_playlists(&library_payload)?;
    playlists.truncate(MAX_PLAYLISTS);

    // The library landing page is the only page that reliably carries the
    // account identity. It is optional: a missing name must not fail import.
    if account_name.is_none() {
        if let Ok(landing) = browse(
            &client,
            &cookie_header,
            &authorization,
            &browse_body("FEmusic_library_landing"),
        ) {
            account_name = find_account_name(&landing);
        }
    }

    let mut total_playlist_tracks = 0usize;
    for playlist in &mut playlists {
        if total_playlist_tracks >= MAX_TOTAL_PLAYLIST_TRACKS {
            break;
        }
        // Be polite to the web endpoint; this is a user-initiated import.
        std::thread::sleep(Duration::from_millis(180));
        let remaining = MAX_TOTAL_PLAYLIST_TRACKS - total_playlist_tracks;
        match fetch_playlist_tracks(
            &client,
            &cookie_header,
            &authorization,
            &playlist.id,
            MAX_PLAYLIST_TRACKS.min(remaining),
        ) {
            Ok(tracks) => {
                total_playlist_tracks = total_playlist_tracks.saturating_add(tracks.len());
                playlist.tracks = tracks;
            }
            // Keep the playlist row even when its track list could not be
            // read, matching how other provider imports report partial data.
            Err(_) => playlist.tracks.clear(),
        }
        if let Some(count) = playlist.track_count {
            if playlist.tracks.len() as u64 > count {
                playlist.tracks.truncate(count as usize);
            }
        }
    }

    let liked_songs =
        fetch_liked_songs(&client, &cookie_header, &authorization).unwrap_or_default();

    Ok(YtMusicLibrary {
        account_name,
        playlists,
        liked_songs,
    })
}

fn fetch_playlist_tracks(
    client: &reqwest::blocking::Client,
    cookie_header: &str,
    authorization: &str,
    playlist_id: &str,
    limit: usize,
) -> Result<Vec<YtMusicTrack>, String> {
    let browse_id = normalize_liked_playlist_browse_id(playlist_id)
        .ok_or_else(|| "YouTube Music returned an invalid playlist identifier".to_string())?;
    let mut payload = browse(
        client,
        cookie_header,
        authorization,
        &browse_body(&browse_id),
    )?;
    let mut tracks = parse_track_response(&payload)?;
    let mut seen = tracks
        .iter()
        .map(|track| track.video_id.clone())
        .collect::<HashSet<_>>();
    let mut seen_tokens = HashSet::new();

    for _ in 0..MAX_CONTINUATIONS {
        if tracks.len() >= limit {
            break;
        }
        let Some(token) = find_continuation(&payload) else {
            break;
        };
        if !seen_tokens.insert(token.clone()) {
            break;
        }
        payload = browse(
            client,
            cookie_header,
            authorization,
            &continuation_body(&token),
        )?;
        let batch = parse_track_response(&payload)?;
        if batch.is_empty() {
            break;
        }
        for track in batch {
            if seen.insert(track.video_id.clone()) {
                tracks.push(track);
                if tracks.len() >= limit {
                    break;
                }
            }
        }
    }
    tracks.truncate(limit);
    Ok(tracks)
}

fn fetch_liked_songs(
    client: &reqwest::blocking::Client,
    cookie_header: &str,
    authorization: &str,
) -> Result<Vec<YtMusicTrack>, String> {
    let mut payload = browse(client, cookie_header, authorization, &browse_body("VLLM"))?;
    let mut tracks = parse_track_response(&payload)?;
    let mut seen = tracks
        .iter()
        .map(|track| track.video_id.clone())
        .collect::<HashSet<_>>();
    let mut seen_tokens = HashSet::new();

    for _ in 0..MAX_CONTINUATIONS {
        if tracks.len() >= MAX_LIKED_TRACKS {
            break;
        }
        let Some(token) = find_continuation(&payload) else {
            break;
        };
        if !seen_tokens.insert(token.clone()) {
            break;
        }
        payload = browse(
            client,
            cookie_header,
            authorization,
            &continuation_body(&token),
        )?;
        let batch = parse_track_response(&payload)?;
        if batch.is_empty() {
            break;
        }
        for track in batch {
            if seen.insert(track.video_id.clone()) {
                tracks.push(track);
                if tracks.len() >= MAX_LIKED_TRACKS {
                    break;
                }
            }
        }
    }
    tracks.truncate(MAX_LIKED_TRACKS);
    Ok(tracks)
}

fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

/// Parses the playlists shown in the YouTube Music library landing response.
/// Only real playlist browse IDs (`VL...`) are accepted; radio mixes and
/// album pages are not account playlists. Liked Music is imported separately.
fn parse_library_playlists(payload: &Value) -> Result<Vec<YtMusicPlaylist>, String> {
    if payload.get("contents").is_none() {
        return Err(
            "YouTube Music did not return a library page. The session may have expired; sign in again."
                .to_string(),
        );
    }
    let mut playlists = Vec::new();
    let mut seen = HashSet::new();
    visit_objects(payload, &mut |object| {
        if playlists.len() >= MAX_PLAYLISTS {
            return;
        }
        if let Some(row) = object.get("musicTwoRowItemRenderer") {
            if let Some(playlist) = parse_two_row_playlist(row) {
                if seen.insert(playlist.id.clone()) {
                    playlists.push(playlist);
                }
            }
            return;
        }
        if let Some(row) = object.get("musicResponsiveListItemRenderer") {
            if let Some(playlist) = parse_responsive_playlist(row) {
                if seen.insert(playlist.id.clone()) {
                    playlists.push(playlist);
                }
            }
        }
    });
    Ok(playlists)
}

fn parse_two_row_playlist(row: &Value) -> Option<YtMusicPlaylist> {
    let browse_id = row
        .pointer("/navigationEndpoint/browseEndpoint/browseId")?
        .as_str()?;
    let id = playlist_id_from_browse_id(browse_id)?;
    let name = text_runs(row.get("title")?);
    if name.trim().is_empty() {
        return None;
    }
    let subtitle = row.get("subtitle").map(text_runs).unwrap_or_default();
    Some(YtMusicPlaylist {
        id,
        name,
        track_count: item_count_from_text(&subtitle),
        tracks: Vec::new(),
    })
}

fn parse_responsive_playlist(row: &Value) -> Option<YtMusicPlaylist> {
    let browse_id = row
        .pointer("/navigationEndpoint/browseEndpoint/browseId")
        .and_then(Value::as_str)
        .or_else(|| {
            row.pointer(
                "/overlay/musicItemThumbnailOverlayRenderer/content/musicPlayButtonRenderer/playNavigationEndpoint/watchEndpoint/playlistId",
            )
            .and_then(Value::as_str)
        })?;
    let id = playlist_id_from_browse_id(browse_id)?;
    let name = flex_text(row, 0);
    if name.trim().is_empty() {
        return None;
    }
    let subtitle = flex_text(row, 1);
    Some(YtMusicPlaylist {
        id,
        name,
        track_count: item_count_from_text(&subtitle),
        tracks: Vec::new(),
    })
}

/// Normalizes a browse ID into a bare playlist ID. `VLPL...` becomes
/// `PL...`; `LM` (Liked Music) is handled by the liked-songs request and is
/// therefore rejected here.
fn playlist_id_from_browse_id(browse_id: &str) -> Option<String> {
    let id = browse_id.strip_prefix("VL").unwrap_or(browse_id);
    // Real account playlists use PL ids. Radio mixes (RD), albums (MPRE /
    // OLAK) and Liked Music (LM) must not be imported as user playlists.
    if !id.starts_with("PL") || id == "LM" || id.starts_with("RD") {
        return None;
    }
    if id.len() > 128
        || !id
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
    {
        return None;
    }
    Some(id.to_string())
}

fn normalize_liked_playlist_browse_id(id: &str) -> Option<String> {
    if id == "LM" {
        return Some("VLLM".into());
    }
    let bare = id.strip_prefix("VL").unwrap_or(id);
    if bare.is_empty()
        || bare == "LM"
        || bare.len() > 128
        || !bare
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
    {
        return None;
    }
    Some(format!("VL{bare}"))
}

/// Parses the track rows from a playlist page or continuation. A response
/// with neither `contents` nor `continuationContents` is treated as
/// malformed instead of an empty successful import.
fn parse_track_response(payload: &Value) -> Result<Vec<YtMusicTrack>, String> {
    if payload.get("contents").is_none() && payload.get("continuationContents").is_none() {
        return Err("YouTube Music returned an unexpected playlist response".into());
    }
    let mut tracks = Vec::new();
    let mut seen = HashSet::new();
    visit_objects(payload, &mut |object| {
        if let Some(row) = object.get("musicResponsiveListItemRenderer") {
            if let Some(track) = parse_track_row(row) {
                if seen.insert(track.video_id.clone()) {
                    tracks.push(track);
                }
            }
        }
    });
    Ok(tracks)
}

fn parse_track_row(row: &Value) -> Option<YtMusicTrack> {
    let video_id = row
        .pointer("/playlistItemData/videoId")
        .and_then(Value::as_str)
        .or_else(|| {
            row.pointer(
                "/overlay/musicItemThumbnailOverlayRenderer/content/musicPlayButtonRenderer/playNavigationEndpoint/watchEndpoint/videoId",
            )
            .and_then(Value::as_str)
        })?;
    if video_id.is_empty()
        || !video_id
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
    {
        return None;
    }
    let title = flex_text(row, 0);
    if title.is_empty() {
        return None;
    }
    let mut artist = flex_text(row, 1);
    let mut album = flex_text(row, 2);
    if artist.is_empty() {
        artist = "Unknown artist".into();
    }
    // YouTube Music often packs "Artist • Album" in one column. Split it so
    // the imported model keeps the two fields apart.
    if album.is_empty() {
        let split = artist
            .split_once(" • ")
            .map(|(left, right)| (left.trim().to_string(), right.trim().to_string()));
        if let Some((left, right)) = split {
            artist = left;
            album = right;
        }
    }
    if album == artist
        || album.eq_ignore_ascii_case("song")
        || parse_duration_text(&album).is_some()
    {
        album.clear();
    }
    let album = if album.trim().is_empty() {
        None
    } else {
        Some(album)
    };
    let duration_secs = duration_from_row(row);
    Some(YtMusicTrack {
        video_id: video_id.to_string(),
        title,
        artist,
        album,
        duration_secs,
    })
}

fn flex_text(row: &Value, index: usize) -> String {
    row.pointer(&format!(
        "/flexColumns/{index}/musicResponsiveListItemFlexColumnRenderer/text"
    ))
    .map(text_runs)
    .unwrap_or_default()
}

fn duration_from_row(row: &Value) -> Option<u64> {
    if let Some(columns) = row.get("fixedColumns").and_then(Value::as_array) {
        for column in columns {
            let text = column
                .pointer("/musicResponsiveListItemFixedColumnRenderer/text")
                .map(text_runs)
                .unwrap_or_default();
            if let Some(seconds) = parse_duration_text(&text) {
                return Some(seconds);
            }
        }
    }
    for index in 0..4 {
        let text = flex_text(row, index);
        if let Some(seconds) = parse_duration_text(&text) {
            return Some(seconds);
        }
    }
    None
}

fn text_runs(value: &Value) -> String {
    let joined = value
        .get("runs")
        .and_then(Value::as_array)
        .map(|runs| {
            runs.iter()
                .filter_map(|run| run.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join("")
        })
        .unwrap_or_else(|| {
            value
                .get("simpleText")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string()
        });
    joined.trim().to_string()
}

/// Reads the item count that precedes "song(s)" or "track(s)" in a
/// subtitle. Taking the first number in the string would turn a title such
/// as "2024 Mix" into a 2024-track playlist.
fn item_count_from_text(text: &str) -> Option<u64> {
    let lower = text.to_ascii_lowercase();
    for marker in ["songs", "song", "tracks", "track", "videos", "video"] {
        let Some(position) = lower.find(marker) else {
            continue;
        };
        let before = &lower[..position];
        let digits = before
            .trim_end()
            .chars()
            .rev()
            .take_while(|ch| ch.is_ascii_digit())
            .collect::<String>();
        if digits.is_empty() {
            continue;
        }
        let digits = digits.chars().rev().collect::<String>();
        if let Ok(count) = digits.parse::<u64>() {
            return Some(count);
        }
    }
    None
}

fn parse_duration_text(text: &str) -> Option<u64> {
    let trimmed = text.trim();
    if !trimmed.chars().all(|ch| ch.is_ascii_digit() || ch == ':') {
        return None;
    }
    let parts = trimmed
        .split(':')
        .map(|part| part.parse::<u64>().ok())
        .collect::<Option<Vec<_>>>()?;
    match parts.as_slice() {
        [minutes, seconds] if *seconds < 60 => Some(minutes * 60 + seconds),
        [hours, minutes, seconds] if *minutes < 60 && *seconds < 60 => {
            Some(hours * 3600 + minutes * 60 + seconds)
        }
        _ => None,
    }
}

fn find_continuation(payload: &Value) -> Option<String> {
    let mut found = None;
    visit_objects(payload, &mut |object| {
        if found.is_some() {
            return;
        }
        if let Some(token) = object
            .pointer("/continuationEndpoint/continuationCommand/token")
            .and_then(Value::as_str)
            .or_else(|| {
                object
                    .pointer("/nextContinuationData/continuation")
                    .and_then(Value::as_str)
            })
        {
            if !token.is_empty() && token.len() <= 8192 {
                found = Some(token.to_string());
            }
        }
    });
    found
}

fn find_account_name(payload: &Value) -> Option<String> {
    let mut found = None;
    visit_objects(payload, &mut |object| {
        if found.is_some() {
            return;
        }
        for key in ["accountName", "channelHandle", "ownerName"] {
            if let Some(name) = object.get(key).and_then(Value::as_str) {
                let name = name.trim();
                if !name.is_empty() && name.len() <= 120 {
                    found = Some(name.to_string());
                    return;
                }
            }
        }
    });
    found
}

/// Depth-first walk over every JSON object. Used for renderer discovery so
/// the importer survives YouTube Music moving a shelf between wrappers.
fn visit_objects<F: FnMut(&Value)>(value: &Value, visit: &mut F) {
    match value {
        Value::Object(map) => {
            visit(value);
            for child in map.values() {
                visit_objects(child, visit);
            }
        }
        Value::Array(items) => {
            for child in items {
                visit_objects(child, visit);
            }
        }
        _ => {}
    }
}

fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        let _ = write!(out, "{byte:02x}");
    }
    out
}

/// SHA-1 (FIPS 180-1), implemented locally because the workspace depends on
/// SHA-2, not SHA-1, and this must not add a dependency just for one header.
fn sha1(data: &[u8]) -> [u8; 20] {
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut message = data.to_vec();
    message.push(0x80);
    while message.len() % 64 != 56 {
        message.push(0);
    }
    message.extend_from_slice(&bit_len.to_be_bytes());

    let mut h: [u32; 5] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0];
    for chunk in message.chunks_exact(64) {
        let mut words = [0u32; 80];
        for (index, word) in chunk.chunks_exact(4).enumerate().take(16) {
            words[index] = u32::from_be_bytes([word[0], word[1], word[2], word[3]]);
        }
        for index in 16..80 {
            words[index] =
                (words[index - 3] ^ words[index - 8] ^ words[index - 14] ^ words[index - 16])
                    .rotate_left(1);
        }
        let (mut a, mut b, mut c, mut d, mut e) = (h[0], h[1], h[2], h[3], h[4]);
        for (index, &word) in words.iter().enumerate() {
            let (f, k) = match index {
                0..=19 => ((b & c) | ((!b) & d), 0x5A827999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9EBA1),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1BBCDC),
                _ => (b ^ c ^ d, 0xCA62C1D6),
            };
            let tmp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(word);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = tmp;
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
    }
    let mut out = [0u8; 20];
    for (index, word) in h.iter().enumerate() {
        out[index * 4..index * 4 + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_cookie_file(contents: &str) -> std::path::PathBuf {
        let unique = format!(
            "raptor-ytmusic-cookies-{}-{}.txt",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        );
        let path = std::env::temp_dir().join(unique);
        std::fs::write(&path, contents).expect("write cookie fixture");
        path
    }

    fn signed_in_cookie_file() -> String {
        [
            "# Netscape HTTP Cookie File",
            "#HttpOnly_.youtube.com\tTRUE\t/\tTRUE\t0\tSAPISID\tsapisid-value",
            ".youtube.com\tTRUE\t/\tTRUE\t0\tSID\tsid-value",
            ".youtube.com\tTRUE\t/\tTRUE\t0\t__Secure-3PSID\tsecure-sid-value",
            ".google.com\tTRUE\t/\tTRUE\t0\tNID\tnid-value",
            "example.com\tTRUE\t/\tFALSE\t0\tOTHER\tnot-sent",
        ]
        .join("\n")
    }

    fn two_row_playlist(browse_id: &str, title: &str, subtitle: &str) -> Value {
        serde_json::json!({
            "musicTwoRowItemRenderer": {
                "title": {"runs": [{"text": title}]},
                "subtitle": {"runs": [{"text": subtitle}]},
                "navigationEndpoint": {"browseEndpoint": {"browseId": browse_id}}
            }
        })
    }

    fn track_row(
        video_id: &str,
        title: &str,
        artist: &str,
        album: Option<&str>,
        duration: &str,
    ) -> Value {
        let mut flex = vec![
            serde_json::json!({"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": title}]}}}),
            serde_json::json!({"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": artist}]}}}),
        ];
        if let Some(album) = album {
            flex.push(serde_json::json!({
                "musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": album}]}}
            }));
        }
        serde_json::json!({
            "musicResponsiveListItemRenderer": {
                "playlistItemData": {"videoId": video_id},
                "flexColumns": flex,
                "fixedColumns": [{
                    "musicResponsiveListItemFixedColumnRenderer": {
                        "text": {"runs": [{"text": duration}]}
                    }
                }]
            }
        })
    }

    #[test]
    fn sha1_matches_the_standard_vectors() {
        assert_eq!(
            hex(&sha1(b"abc")),
            "a9993e364706816aba3e25717850c26c9cd0d89d"
        );
        assert_eq!(hex(&sha1(b"")), "da39a3ee5e6b4b0d3255bfef95601890afd80709");
        assert_eq!(
            hex(&sha1(b"The quick brown fox jumps over the lazy dog")),
            "2fd4e1c67a2d28fced849ee1bb76e7391b93eb12"
        );
    }

    #[test]
    fn sapisid_hash_uses_the_google_header_shape() {
        let header = sapisid_hash("sapisid", 1_700_000_000);
        let (_, digest) = header.split_once('_').expect("timestamp_digest");
        assert!(header.starts_with("SAPISIDHASH 1700000000_"));
        assert_eq!(digest.len(), 40);
        assert!(digest.chars().all(|ch| ch.is_ascii_hexdigit()));
    }

    #[test]
    fn parses_a_signed_in_netscape_cookie_file() {
        let path = temp_cookie_file(&signed_in_cookie_file());
        let header = cookie_header_from_file(&path).expect("signed in cookie file");
        assert!(header.contains("SAPISID=sapisid-value"));
        assert!(header.contains("SID=sid-value"));
        assert!(header.contains("NID=nid-value"));
        assert!(!header.contains("OTHER=not-sent"));
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn rejects_a_logged_out_cookie_file() {
        let path =
            temp_cookie_file(".youtube.com\tTRUE\t/\tTRUE\t0\tVISITOR_INFO1_LIVE\tvisitor\n");
        let error = cookie_header_from_file(&path).expect_err("logged out file must fail");
        assert!(error.contains("not signed in"));
        assert!(!error.contains("visitor"));
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn rejects_cookie_values_that_could_split_the_header() {
        let path = temp_cookie_file(
            ".youtube.com\tTRUE\t/\tTRUE\t0\tSAPISID\tbad\rmore\n\
             .youtube.com\tTRUE\t/\tTRUE\t0\tSID\tsid\n",
        );
        assert!(cookie_header_from_file(&path).is_err());
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn parses_and_deduplicates_library_playlists() {
        let payload = serde_json::json!({
            "contents": {
                "sectionListRenderer": {
                    "contents": [{
                        "gridRenderer": {
                            "items": [
                                two_row_playlist("VLPLfirst", "Night Drive", "Playlist • 12 songs"),
                                two_row_playlist("VLPLfirst", "Night Drive", "Playlist • 12 songs"),
                                two_row_playlist("VLPLsecond", "Focus", "Playlist • 4 songs"),
                                two_row_playlist("VLLM", "Liked Music", "Playlist"),
                                two_row_playlist("RDCLAK5uy", "Radio", "Mix")
                            ]
                        }
                    }]
                }
            }
        });
        let playlists = parse_library_playlists(&payload).expect("valid library page");
        assert_eq!(playlists.len(), 2);
        assert_eq!(playlists[0].id, "PLfirst");
        assert_eq!(playlists[0].name, "Night Drive");
        assert_eq!(playlists[0].track_count, Some(12));
        assert_eq!(playlists[1].id, "PLsecond");
    }

    #[test]
    fn malformed_library_page_is_an_error_not_an_empty_success() {
        assert!(parse_library_playlists(&serde_json::json!({})).is_err());
        let empty = parse_library_playlists(&serde_json::json!({"contents": {}}))
            .expect("structurally valid empty library");
        assert!(empty.is_empty());
    }

    #[test]
    fn parses_playlist_tracks_from_flex_columns_and_duration() {
        let payload = serde_json::json!({
            "contents": {
                "singleColumnBrowseResultsRenderer": {
                    "tabs": [{"tabRenderer": {"content": {
                        "sectionListRenderer": {"contents": [{
                            "musicPlaylistShelfRenderer": {"contents": [
                                track_row("dQw4w9WgXcQ", "Night Drive", "Independent Artist", Some("After Hours"), "3:45"),
                                track_row("aB3dEfGhIjK", "Short Song", "Indie Channel", None, "0:59")
                            ]}
                        }]}
                    }}}]
                }
            }
        });
        let tracks = parse_track_response(&payload).expect("valid playlist page");
        assert_eq!(tracks.len(), 2);
        assert_eq!(tracks[0].video_id, "dQw4w9WgXcQ");
        assert_eq!(tracks[0].title, "Night Drive");
        assert_eq!(tracks[0].artist, "Independent Artist");
        assert_eq!(tracks[0].album.as_deref(), Some("After Hours"));
        assert_eq!(tracks[0].duration_secs, Some(225));
        assert_eq!(tracks[1].album, None);
        assert_eq!(tracks[1].duration_secs, Some(59));
    }

    #[test]
    fn splits_artist_and_album_when_youtube_music_packs_one_column() {
        let payload = serde_json::json!({
            "contents": {"musicPlaylistShelfRenderer": {"contents": [
                track_row("dQw4w9WgXcQ", "Night Drive", "Independent Artist • After Hours", None, "3:45")
            ]}}
        });
        let tracks = parse_track_response(&payload).unwrap();
        assert_eq!(tracks[0].artist, "Independent Artist");
        assert_eq!(tracks[0].album.as_deref(), Some("After Hours"));
    }

    #[test]
    fn malformed_playlist_page_is_an_error_and_empty_page_is_valid() {
        assert!(parse_track_response(&serde_json::json!({})).is_err());
        let empty = parse_track_response(&serde_json::json!({
            "continuationContents": {"musicPlaylistShelfContinuation": {"contents": []}}
        }))
        .expect("empty continuation is valid");
        assert!(empty.is_empty());
    }

    #[test]
    fn finds_continuations_from_both_known_shapes() {
        let nested = serde_json::json!({
            "contents": [{"continuationItemRenderer": {"continuationEndpoint": {
                "continuationCommand": {"token": "token-a"}
            }}}]
        });
        assert_eq!(find_continuation(&nested).as_deref(), Some("token-a"));
        let legacy = serde_json::json!({
            "nextContinuationData": {"continuation": "token-b"}
        });
        assert_eq!(find_continuation(&legacy).as_deref(), Some("token-b"));
    }

    #[test]
    fn durations_only_accept_real_clock_text() {
        assert_eq!(parse_duration_text("3:45"), Some(225));
        assert_eq!(parse_duration_text("1:02:03"), Some(3723));
        assert_eq!(parse_duration_text("12 songs"), None);
        assert_eq!(parse_duration_text("3:99"), None);
        assert_eq!(parse_duration_text(""), None);
    }

    #[test]
    fn playlist_ids_are_normalized_and_auto_mixes_are_rejected() {
        assert_eq!(
            playlist_id_from_browse_id("VLPLabc").as_deref(),
            Some("PLabc")
        );
        assert_eq!(
            playlist_id_from_browse_id("PLabc").as_deref(),
            Some("PLabc")
        );
        assert_eq!(playlist_id_from_browse_id("VLLM"), None);
        assert_eq!(playlist_id_from_browse_id("RDCLAK5uy"), None);
        assert_eq!(playlist_id_from_browse_id("MPREb_album"), None);
        assert_eq!(playlist_id_from_browse_id("VLbad id"), None);
        assert_eq!(
            normalize_liked_playlist_browse_id("PLabc").as_deref(),
            Some("VLPLabc")
        );
        assert_eq!(
            normalize_liked_playlist_browse_id("LM").as_deref(),
            Some("VLLM")
        );
    }
}
