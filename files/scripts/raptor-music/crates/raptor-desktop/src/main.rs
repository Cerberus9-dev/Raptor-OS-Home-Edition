#![allow(dead_code)]

use raptor_audio::player::AudioPlayer;
use raptor_audio::decoder::AudioDecoder;
use raptor_core::models::{AudioTuning, PlaybackSource, PlayerEvent, Track};
use raptor_core::providers::{Provider, SearchHit};
use raptor_library::{LibraryDatabase, QueueEntry};
use std::io::{Read, Write};
use std::path::Path;
use std::sync::{Arc, Mutex};
use uuid::Uuid;

// The generated UI module (from ui/app.slint via build.rs).
slint::include_modules!();

struct AppState {
    db: Arc<Mutex<LibraryDatabase>>,
    player: Arc<AudioPlayer>,
    tracks: Mutex<Vec<Track>>,
    queue: Mutex<Vec<QueueEntry>>,
    /// Session token of the currently-playing track, if any.
    active: Mutex<Option<Uuid>>,
    /// True while a play command is in flight so rapid clicks don't double-start.
    playing_token: Mutex<Option<Uuid>>,
    /// Active Discord presence connection, if connected. Kept alive so the
    /// activity persists and can be refreshed with the playing track.
    discord: Mutex<Option<raptor_core::discord::RpcClient<raptor_core::discord::UnixTransport>>>,
    /// Authenticated Spotify client, when the user has logged in.
    spotify: Mutex<Option<raptor_core::spotify_auth::SpotifyClient>>,
    /// Latest unified Spotify search results (songs/albums/artists/playlists).
    search_items: Mutex<Vec<raptor_core::spotify_auth::SearchItem>>,
    /// Currently selected search category: "all", "songs", "artists", "albums", "playlists".
    search_category: Mutex<String>,
}

fn fmt_time(secs: u64) -> String {
    format!("{}:{:02}", secs / 60, secs % 60)
}

/// Parse a query string into a map (minimal, for the OAuth redirect).
fn parse_query(query: &str) -> Vec<(String, String)> {
    query
        .split('&')
        .filter_map(|pair| {
            let (k, v) = pair.split_once('=')?;
            Some((urlencoding_decode(k), urlencoding_decode(v)))
        })
        .collect()
}

fn urlencoding_decode(s: &str) -> String {
    // Percent-decode (+ as space) sufficient for OAuth params.
    let bytes = s.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => out.push(b' '),
            b'%' if i + 2 < bytes.len() => {
                let hex = &s[i + 1..i + 3];
                if let Ok(b) = u8::from_str_radix(hex, 16) {
                    out.push(b);
                    i += 2;
                }
            }
            b => out.push(b),
        }
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Perform the Spotify PKCE login: build the authorize URL, open it in the
/// default browser, capture the `code` from a loopback redirect, and exchange
/// it for a stored session. Returns a human-readable status.
fn spotify_login() -> Result<String, String> {
    let client_id =
        std::env::var("SPOTIFY_CLIENT_ID").map_err(|_| "set SPOTIFY_CLIENT_ID".to_string())?;
    let client = raptor_core::spotify_auth::SpotifyClient::new(client_id);
    let (auth_url, pkce) = client.authorize_url().map_err(|e| e.to_string())?;

    // Listen on the redirect port before opening the browser so we're ready.
    let listener = std::net::TcpListener::bind("127.0.0.1:8888")
        .map_err(|e| format!("cannot bind loopback redirect port: {e}"))?;
    let handle = std::thread::spawn(move || -> std::io::Result<String> {
        // Accept one connection and return the query string.
        let (mut stream, _) = listener.accept()?;
        let mut buf = [0u8; 4096];
        let _n = stream.read(&mut buf)?;
        let req = String::from_utf8_lossy(&buf);
        let request_line = req.split("\r\n").next().unwrap_or("");
        let target = request_line.split_whitespace().nth(1).unwrap_or("");
        let query = target.split('?').nth(1).unwrap_or("");
        // Respond so the browser shows a friendly page.
        let body = "Raptor Music: Spotify authorized. You can close this tab.";
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n{body}"
        );
        stream.write_all(response.as_bytes())?;
        Ok(query.to_string())
    });

    // Open the browser.
    let _ = std::process::Command::new("xdg-open").arg(&auth_url).spawn();
    // Also try common alternatives if xdg-open is absent.
    if std::process::Command::new("xdg-open").arg("--help").output().is_err() {
        let _ = std::process::Command::new("gio").arg("open").arg(&auth_url).spawn();
    }

let joined = handle
        .join()
        .map_err(|_| "login thread panicked".to_string())?;
    let query = joined.map_err(|e| format!("login redirect failed: {e}"))?;
    let params = parse_query(&query);
    let mut code = None;
    let mut error = None;
    for (k, v) in &params {
        match k.as_str() {
            "code" => code = Some(v.clone()),
            "error" => error = Some(v.clone()),
            _ => {}
        }
    }
    if let Some(e) = error {
        return Err(format!("Spotify login denied: {e}"));
    }
    let code = code.ok_or_else(|| "no authorization code received".to_string())?;

    let tokens = client
        .exchange_code(&code, &pkce.verifier)
        .map_err(|e| e.to_string())?;
    tokens.save().map_err(|e| e.to_string())?;
    Ok("Spotify: logged in".to_string())
}

/// Get the Spotify client, logging in first if no valid session exists.
fn ensure_spotify_client(
    slot: &Mutex<Option<raptor_core::spotify_auth::SpotifyClient>>,
) -> Result<raptor_core::spotify_auth::SpotifyClient, String> {
    let guard = slot.lock().unwrap();
    if let Some(c) = guard.as_ref() {
        if c.is_connected() {
            return Ok(c.clone());
        }
    }
    drop(guard);
    // Rebuild and attempt login.
    let client = raptor_core::spotify_auth::SpotifyClient::new(
        std::env::var("SPOTIFY_CLIENT_ID").unwrap_or_default(),
    );
    if client.is_connected() {
        *slot.lock().unwrap() = Some(client.clone());
        return Ok(client);
    }
    spotify_login()?;
    *slot.lock().unwrap() = Some(client.clone());
    Ok(client)
}

/// Discord Application ID for presence. Overridable via env for dev/testing;
/// falls back to a placeholder that only works if the developer registers an
/// app with that ID. When unset/placeholder, presence still connects but may
/// be rejected by Discord.
fn discord_client_id() -> String {
    std::env::var("RAPTOR_DISCORD_APP_ID")
        .unwrap_or_else(|_| "1300000000000000000".into())
}

/// Build the parallel string/bool arrays the Slint list expects. The index in
/// these arrays is the row index that `play_row`/`add_to_queue` receive.
/// Build the parallel arrays the Slint list expects. The index in these arrays
/// is the row index that `play_row`/`add_to_queue`/`open_item` receive.
/// Entity rows (albums/artists/playlists) carry their id/kind in the last two
/// arrays; song rows have empty entity fields.
fn set_track_rows(ui: &App, tracks: &[Track], entity_ids: &[String], entity_kinds: &[String]) {
    let titles: Vec<slint::SharedString> = tracks.iter().map(|t| t.title.as_str().into()).collect();
    let artists: Vec<slint::SharedString> = tracks
        .iter()
        .map(|t| if t.artist.is_empty() { "Unknown artist".into() } else { t.artist.as_str().into() })
        .collect();
    let remote: Vec<bool> = tracks
        .iter()
        .map(|t| matches!(t.source, PlaybackSource::RemoteStream { .. }))
        .collect();
    let albums: Vec<slint::SharedString> = tracks
        .iter()
        .map(|t| t.album.as_deref().unwrap_or("").into())
        .collect();
    ui.set_track_titles(slint::ModelRc::new(slint::VecModel::from(titles)));
    ui.set_track_artists(slint::ModelRc::new(slint::VecModel::from(artists)));
    ui.set_track_albums(slint::ModelRc::new(slint::VecModel::from(albums)));
    ui.set_track_remote(slint::ModelRc::new(slint::VecModel::from(remote)));
    ui.set_track_entity_id(slint::ModelRc::new(slint::VecModel::from(
        entity_ids.iter().map(|s| s.as_str().into()).collect::<Vec<_>>(),
    )));
    ui.set_track_entity_kind(slint::ModelRc::new(slint::VecModel::from(
        entity_kinds.iter().map(|s| s.as_str().into()).collect::<Vec<_>>(),
    )));
}

/// Build display rows (tracks + entity placeholders) from unified search items
/// for a category. Songs become playable tracks; albums/artists/playlists
/// become entity rows that load their contents when opened.
fn items_to_rows(
    items: &[raptor_core::spotify_auth::SearchItem],
    category: &str,
) -> (Vec<Track>, Vec<String>, Vec<String>) {
    let matches = |k: &str| match category {
        "songs" => matches!(k, "track"),
        "artists" => matches!(k, "artist"),
        "albums" => matches!(k, "album"),
        "playlists" => matches!(k, "playlist"),
        _ => true,
    };
    let mut tracks = Vec::new();
    let mut ids = Vec::new();
    let mut kinds = Vec::new();
    for item in items {
        if !matches(item.kind_name()) {
            continue;
        }
        match item.kind {
            raptor_core::spotify_auth::SearchKind::Track => {
                let track = raptor_core::providers::track_from_hit(
                    "spotify",
                    &raptor_core::providers::SearchHit::new(
                        item.title.clone(),
                        item.subtitle.clone(),
                        format!("spotify:track:{}", item.id),
                    ),
                );
                tracks.push(track);
                ids.push(String::new());
                kinds.push(String::new());
            }
            _ => {
                // Entity placeholder track; the source is never played directly,
                // open_item handles it.
                let label = match item.kind {
                    raptor_core::spotify_auth::SearchKind::Album => format!("Album: {}", item.title),
                    raptor_core::spotify_auth::SearchKind::Artist => format!("Artist: {}", item.title),
                    _ => format!("Playlist: {}", item.title),
                };
                tracks.push(Track {
                    id: Uuid::new_v4(),
                    title: label,
                    artist: item.subtitle.clone(),
                    album: None,
                    duration_secs: None,
                    source: PlaybackSource::Unknown { raw_type: "entity".into() },
                });
                ids.push(item.id.clone());
                kinds.push(item.kind_name().to_string());
            }
        }
    }
    (tracks, ids, kinds)
}

fn set_queue_rows(ui: &App, queue: &[QueueEntry], tracks: &[Track]) {
    let titles: Vec<slint::SharedString> = queue
        .iter()
        .filter_map(|e| tracks.iter().find(|t| t.id == e.track_id))
        .map(|t| t.title.as_str().into())
        .collect();
    ui.set_queue_titles(slint::ModelRc::new(slint::VecModel::from(titles)));
}

fn preset_for(name: &str) -> AudioTuning {
    match name {
        "Flat" => AudioTuning::preset_flat(),
        "Vinyl" => AudioTuning::preset_vinyl(),
        "Rock" => AudioTuning::preset_rock(),
        _ => AudioTuning::preset_spotify(),
    }
}

/// Resolve a queue entry to its track and playable source, falling back to the
/// library when the entry is missing.
fn lookup_track<'a>(tracks: &'a [Track], _queue: &[QueueEntry], entry: Option<&QueueEntry>) -> Option<(Track, Uuid)> {
    if let Some(e) = entry {
        if let Some(t) = tracks.iter().find(|t| t.id == e.track_id) {
            return Some((t.clone(), e.queue_entry_id));
        }
    }
    tracks.first().map(|t| (t.clone(), Uuid::new_v4()))
}

/// Convert a track's source into something the player can actually open.
/// Local files pass through; a direct `url` stream passes through; any other
/// remote provider (spotify/youtube) is resolved through its connector to a
/// direct stream URL. Returns the source and an optional human-readable error.
fn resolve_source(source: &PlaybackSource) -> Result<PlaybackSource, String> {
    match source {
        PlaybackSource::LocalFile { .. } => Ok(source.clone()),
        PlaybackSource::RemoteStream { provider_id, provider_track_id } => {
            if provider_id == "url" {
                return Ok(source.clone());
            }
            let hit = SearchHit::new("", "", provider_track_id.clone());
            let result = match provider_id.as_str() {
                "spotify" => raptor_core::connectors::SpotifyProvider::from_env().resolve(&hit),
                "youtube" | "ytmusic" => raptor_core::connectors::YouTubeProvider.resolve(&hit),
                other => Err(raptor_core::providers::ProviderError::Failed(
                    format!("unsupported provider '{other}'"),
                )),
            };
            match result {
                Ok(s) => Ok(s),
                Err(e) => Err(e.to_string()),
            }
        }
        PlaybackSource::Unknown { raw_type } => Err(format!("unknown source type '{raw_type}'")),
    }
}

fn start_playback(
    st: &Arc<AppState>,
    ui: &App,
    track: &Track,
    queue_entry_id: Uuid,
) {
    // Resolve remote providers (spotify/youtube) to a direct stream URL the
    // audio player can fetch, before handing off to the decoder.
    let source = match resolve_source(&track.source) {
        Ok(s) => s,
        Err(e) => {
            ui.set_now_title("Error".into());
            ui.set_now_artist(e.as_str().into());
            ui.set_playing(false);
            return;
        }
    };
    let token = Uuid::new_v4();
    ui.set_now_title(track.title.as_str().into());
    ui.set_now_artist(track.artist.as_str().into());
    ui.set_now_album(track.album.as_deref().unwrap_or("").into());
    ui.set_playing(true);
    ui.set_duration_label(
        track.duration_secs.map(fmt_time).unwrap_or_else(|| "--:--".into()).as_str().into(),
    );
    if let Err(e) = st.player.play(source, track.id, queue_entry_id, token) {
        ui.set_now_title("Error".into());
        ui.set_now_artist(e.as_str().into());
        ui.set_playing(false);
    } else {
        if let Ok(mut g) = st.active.lock() {
            *g = Some(token);
        }
        if let Ok(mut p) = st.playing_token.lock() {
            *p = Some(token);
        }
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let db_path = std::env::current_dir()?.join("raptor_music.db");
    let mut db = LibraryDatabase::new(&db_path)?;
    let _ = db.run_migrations();
    let db = Arc::new(Mutex::new(db));

    let tracks = db.lock().unwrap().get_all_tracks().unwrap_or_default();
    let queue = db.lock().unwrap().get_queue().unwrap_or_default();

    let player = Arc::new(AudioPlayer::new());
    let state = Arc::new(AppState {
        db: Arc::clone(&db),
        player: Arc::clone(&player),
        tracks: Mutex::new(tracks.clone()),
        queue: Mutex::new(queue.clone()),
        active: Mutex::new(None),
        playing_token: Mutex::new(None),
        discord: Mutex::new(None),
        spotify: Mutex::new(Some(raptor_core::spotify_auth::SpotifyClient::new(
            std::env::var("SPOTIFY_CLIENT_ID").unwrap_or_default(),
        ))),
        search_items: Mutex::new(Vec::new()),
        search_category: Mutex::new("all".into()),
    });

    let ui = App::new()?;
    ui.set_now_title("Nothing playing".into());
    ui.set_now_artist("".into());
    ui.set_now_album("".into());
    ui.set_playing(false);
    ui.set_volume(0.8);
    ui.set_progress(0.0);
    ui.set_position_label("0:00".into());
    ui.set_duration_label("--:--".into());
    set_track_rows(&ui, &tracks, &[], &[]);
    set_queue_rows(&ui, &queue, &tracks);

    // Apply the persisted equalizer preset to the player.
    let initial_preset = std::env::var("RAPTOR_MUSIC_EQ_PRESET").unwrap_or_else(|_| "Spotify".into());
    player.set_tuning(preset_for(&initial_preset));

    // ---- scan a folder ----
    let ui_scan = ui.as_weak();
    let st_scan = Arc::clone(&state);
    ui.on_scan_directory(move || {
        let Some(folder) = rfd::FileDialog::new().pick_folder() else { return };
        let db = Arc::clone(&st_scan.db);
        let st_thread = Arc::clone(&st_scan);
        let ui_weak = ui_scan.clone();
        std::thread::spawn(move || {
            let mut db = match db.lock() {
                Ok(d) => d,
                Err(_) => return,
            };
            import_folder(&folder, &mut db);
            let updated = db.get_all_tracks().unwrap_or_default();
            if let Ok(mut guard) = st_thread.tracks.lock() {
                *guard = updated.clone();
            }
            drop(db);
            let ui = ui_weak.upgrade();
            if let Some(ui) = ui {
                set_track_rows(&ui, &updated, &[], &[]);
            }
        });
    });

    // ---- play a row (index into the displayed library) ----
    let ui_play = ui.as_weak();
    let st_play = Arc::clone(&state);
    ui.on_play_row(move |row: i32| {
        let ui = match ui_play.upgrade() { Some(u) => u, None => return };
        let st = Arc::clone(&st_play);
        let row = row.max(0) as usize;
        let tracks = st.tracks.lock().unwrap().clone();
        let queue = st.queue.lock().unwrap().clone();
        let Some(track) = tracks.get(row) else { return };
        // Reuse the queue entry that points at this track, else synthesize one.
        let entry_id = queue
            .iter()
            .find(|e| e.track_id == track.id)
            .map(|e| e.queue_entry_id)
            .unwrap_or_else(Uuid::new_v4);
        start_playback(&st, &ui, track, entry_id);
    });

    // ---- add a row to the queue (headless re-queue via the library queue) ----
    let ui_add = ui.as_weak();
    let st_add = Arc::clone(&state);
    ui.on_add_to_queue(move |row: i32| {
        let ui = match ui_add.upgrade() { Some(u) => u, None => return };
        let st = Arc::clone(&st_add);
        let row = row.max(0) as usize;
        let tracks = st.tracks.lock().unwrap().clone();
        let Some(track) = tracks.get(row) else { return };
        let entry = QueueEntry {
            queue_entry_id: Uuid::new_v4(),
            track_id: track.id,
            position: 0,
        };
        // Append with the next position and persist the whole queue (the
        // library only exposes a whole-queue save, not an append).
        let mut new_queue = st.queue.lock().unwrap().clone();
        let next_pos = new_queue.len() as i32;
        let mut entry = entry;
        entry.position = next_pos;
        new_queue.push(entry);
        if let Ok(mut db) = st.db.lock() {
            let _ = db.save_queue(&new_queue);
        }
        *st.queue.lock().unwrap() = new_queue;
        let q = st.queue.lock().unwrap().clone();
        let tracks_snapshot = st.tracks.lock().unwrap().clone();
        ui.set_queue_titles(slint::ModelRc::new(slint::VecModel::from(
            q.iter()
                .filter_map(|e| tracks_snapshot.iter().find(|t| t.id == e.track_id))
                .map(|t| t.title.as_str().into())
                .collect::<Vec<_>>(),
        )));
    });

    // ---- play all currently displayed tracks: queue them, then start the first ----
    let ui_playall = ui.as_weak();
    let st_playall = Arc::clone(&state);
    ui.on_play_all(move || {
        let ui = match ui_playall.upgrade() { Some(u) => u, None => return };
        let st = Arc::clone(&st_playall);
        let tracks = st.tracks.lock().unwrap().clone();
        if tracks.is_empty() {
            return;
        }
        // Build queue entries for all displayed tracks, persist, and play the first.
        let mut new_queue = st.queue.lock().unwrap().clone();
        for (i, t) in tracks.iter().enumerate() {
            // Skip ones already queued to keep it idempotent-ish; append all for simplicity.
            let entry = QueueEntry {
                queue_entry_id: Uuid::new_v4(),
                track_id: t.id,
                position: new_queue.len() as i32,
            };
            new_queue.push(entry);
        }
        if let Ok(mut db) = st.db.lock() {
            let _ = db.save_queue(&new_queue);
        }
        *st.queue.lock().unwrap() = new_queue;
        let q = st.queue.lock().unwrap().clone();
        let tracks_snapshot = st.tracks.lock().unwrap().clone();
        ui.set_queue_titles(slint::ModelRc::new(slint::VecModel::from(
            q.iter()
                .filter_map(|e| tracks_snapshot.iter().find(|t| t.id == e.track_id))
                .map(|t| t.title.as_str().into())
                .collect::<Vec<_>>(),
        )));
        // Start playback of the first queued track.
        let first_entry = st.queue.lock().unwrap().first().map(|e| (e.track_id, e.queue_entry_id));
        if let Some((track_id, entry_id)) = first_entry {
            if let Some(track) = tracks_snapshot.iter().find(|t| t.id == track_id) {
                start_playback(&st, &ui, track, entry_id);
            }
        }
    });

    // ---- search ----
    let ui_search = ui.as_weak();
    let st_search = Arc::clone(&state);
    ui.on_search(move |query: slint::SharedString| {
        let ui = match ui_search.upgrade() { Some(u) => u, None => return };
        let scope = ui.get_search_scope();
        if scope == "local" {
            let st = Arc::clone(&st_search);
            let query = query.to_string();
            let tracks = st.tracks.lock().unwrap().clone();
            let q = query.to_lowercase();
            let filtered: Vec<Track> = if q.is_empty() {
                tracks.clone()
            } else {
                tracks
                    .iter()
                    .filter(|t| {
                        t.title.to_lowercase().contains(&q)
                            || t.artist.to_lowercase().contains(&q)
                            || t.album.as_deref().unwrap_or("").to_lowercase().contains(&q)
                    })
                    .cloned()
                    .collect()
            };
            set_track_rows(&ui, &filtered, &[], &[]);
            ui.set_search_status(format!("{} result(s)", filtered.len()).as_str().into());
        } else if scope == "spotify" {
            // Unified Spotify search (songs/albums/artists/playlists) with
            // category tabs.
            let category = ui.get_search_category();
            let st = Arc::clone(&st_search);
            spotify_search(&ui, &st, &query, &category);
        } else {
            // YT Music: search, resolve and store playable tracks.
            let st_remote = Arc::clone(&st_search);
            remote_search(&ui, &st_remote, &query, &scope, None);
        }
    });

    /// Spotify unified search: returns items and populates the UI list for the
    /// active category (songs -> playable tracks; albums/artists/playlists ->
    /// entity rows that load their contents when opened). Stores items so the
    /// category tabs can re-filter without re-querying.
    fn spotify_search(
        ui: &App,
        st: &Arc<AppState>,
        query: &str,
        category: &str,
    ) {
        let client = match st.spotify.lock().unwrap().as_ref() {
            Some(c) if c.is_connected() => c.clone(),
            _ => {
                let ui_weak = ui.as_weak();
                if let Some(ui) = ui_weak.upgrade() {
                    ui.set_search_status("Spotify not logged in — log in to search your catalog (public search needs credentials)".into());
                }
                return;
            }
        };
        let ui_weak = ui.as_weak();
        let st = Arc::clone(st);
        let query = query.to_string();
        let category = category.to_string();
        std::thread::spawn(move || {
            let ui = match ui_weak.upgrade() { Some(u) => u, None => return };
            match client.search_all(&query, 20) {
                Ok(items) => {
                    *st.search_items.lock().unwrap() = items.clone();
                    let (tracks, ids, kinds) = items_to_rows(&items, &category);
                    set_track_rows(&ui, &tracks, &ids, &kinds);
                    ui.set_search_status(
                        format!("{} result(s) — show {} with the tabs", items.len(), category).as_str().into(),
                    );
                }
                Err(e) => {
                    ui.set_search_status(format!("Spotify search failed: {e}").as_str().into());
                }
            }
        });
    }

    /// Search a remote catalog (Spotify / YouTube), resolve hits to direct stream
/// URLs, upsert them into the library, and show the filtered results. Runs
/// the network work on a worker thread and touches the UI on return.
fn remote_search(
    ui: &App,
    st: &Arc<AppState>,
    query: &str,
    scope: &str,
    spotify: Option<raptor_core::spotify_auth::SpotifyClient>,
) {
    let query = query.to_string();
    let scope = scope.to_string();
    let ui_weak = ui.as_weak();
    let st = Arc::clone(st);
    std::thread::spawn(move || {
        let ui = match ui_weak.upgrade() { Some(u) => u, None => return };
        let result: Result<Vec<Track>, String> = (|| {
            let provider_hits = match scope.as_str() {
                "spotify" => {
                    if let Some(client) = &spotify {
                        // Authenticated: unified search across the user's
                        // catalog plus public content via the Web API.
                        let json = client
                            .search(&query, "track,album,artist,playlist", 20)
                            .map_err(|e| e.to_string())?;
                        let mut hits = Vec::new();
                        if let Some(items) = json.pointer("/tracks/items").and_then(|t| t.as_array()) {
                            for item in items {
                                let title = item.get("name").and_then(|t| t.as_str()).unwrap_or("unknown").to_string();
                                let artist = item.pointer("/artists/0/name").and_then(|t| t.as_str()).unwrap_or("").to_string();
                                let album = item.pointer("/album/name").and_then(|t| t.as_str()).map(|t| t.to_string());
                                let uri = item.get("uri").and_then(|u| u.as_str()).unwrap_or("").to_string();
                                if uri.is_empty() { continue; }
                                let mut hit = SearchHit::new(title, artist, uri);
                                hit.album = album;
                                hits.push(hit);
                            }
                        }
                        if hits.is_empty() {
                            return Err("no Spotify tracks found".into());
                        }
                        hits
                    } else {
                        raptor_core::connectors::SpotifyProvider::from_env()
                            .search(&query)
                            .map_err(|e| e.to_string())?
                    }
                }
                "youtube" | "ytmusic" => raptor_core::connectors::YouTubeProvider.search(&query)
                    .map_err(|e| e.to_string())?,
                _ => return Err("choose a connector to search its catalog".into()),
            };
            let mut tracks = Vec::new();
            for hit in provider_hits {
                // Store the hit with its provider id and resolve to a stream
                // lazily at play time (YouTube-wrap for Spotify). This keeps
                // search fast — no per-track yt-dlp extraction during search.
                let provider_id = if scope == "spotify" { "spotify" } else { "youtube" };
                let mut track = raptor_core::providers::track_from_hit(provider_id, &hit);
                track.title = hit.title.clone();
                track.artist = hit.artist.clone();
                track.album = hit.album.clone();
                tracks.push(track);
            }
            if tracks.is_empty() {
                return Err("no results".into());
            }
            Ok(tracks)
        })();

        match result {
            Ok(tracks) => {
                let mut db = match st.db.lock() {
                    Ok(d) => d,
                    Err(_) => return,
                };
                for t in &tracks {
                    let _ = db.upsert_track(t);
                }
                let updated = db.get_all_tracks().unwrap_or_default();
                if let Ok(mut guard) = st.tracks.lock() {
                    *guard = updated.clone();
                }
                let q = query.to_lowercase();
                let filtered: Vec<Track> = if q.is_empty() {
                    updated.clone()
                } else {
                    updated.iter()
                        .filter(|t| {
                            t.title.to_lowercase().contains(&q)
                                || t.artist.to_lowercase().contains(&q)
                                || t.album.as_deref().unwrap_or("").to_lowercase().contains(&q)
                        })
                        .cloned()
                        .collect()
                };
                set_track_rows(&ui, &filtered, &[], &[]);
                ui.set_search_status(
                    format!("{} catalog result(s) from {}", filtered.len(), scope).as_str().into(),
                );
            }
            Err(e) => {
                ui.set_search_status(format!("Search failed: {e}").as_str().into());
            }
        }
    });
}

    // ---- set which catalog the search targets ----
    let ui_scope = ui.as_weak();
    ui.on_set_search_scope(move |scope: slint::SharedString| {
        if let Some(ui) = ui_scope.upgrade() {
            ui.set_search_scope(scope.to_string().as_str().into());
        }
    });

    // ---- play / pause ----
    let ui_toggle = ui.as_weak();
    let st_toggle = Arc::clone(&state);
    ui.on_toggle_play(move || {
        let ui = match ui_toggle.upgrade() { Some(u) => u, None => return };
        let st = Arc::clone(&st_toggle);
        let active = *st.active.lock().unwrap();
        let token = *st.playing_token.lock().unwrap();
        if ui.get_playing() {
            if let Some(t) = active.or(token) {
                st.player.pause(t);
            }
            ui.set_playing(false);
        } else {
            // Resume the active session if paused, else play the first track.
            let can_resume = active.or(token).is_some() && !st.player.get_state().eq(&raptor_core::models::PlayerState::Idle);
            if can_resume {
                if let Some(t) = active.or(token) {
                    st.player.resume(t);
                }
                ui.set_playing(true);
            } else if let Some((track, entry_id)) = lookup_track(
                &st.tracks.lock().unwrap().clone(),
                &st.queue.lock().unwrap().clone(),
                None,
            ) {
                start_playback(&st, &ui, &track, entry_id);
            } else {
                ui.set_now_title("No tracks".into());
                ui.set_now_artist("Scan a folder first".into());
            }
        }
    });

    // ---- next / previous ----
    let ui_next = ui.as_weak();
    let st_next = Arc::clone(&state);
    ui.on_next(move || {
        let ui = match ui_next.upgrade() { Some(u) => u, None => return };
        let st = Arc::clone(&st_next);
        let tracks = st.tracks.lock().unwrap().clone();
        let queue = st.queue.lock().unwrap().clone();
        let current = *st.active.lock().unwrap();
        let idx = queue
            .iter()
            .position(|e| Some(e.queue_entry_id) == current)
            .map(|i| i + 1)
            .unwrap_or(0);
        if let Some(e) = queue.get(idx).or_else(|| queue.first()) {
            if let Some(t) = tracks.iter().find(|t| t.id == e.track_id) {
                start_playback(&st, &ui, t, e.queue_entry_id);
            }
        }
    });
    let ui_prev = ui.as_weak();
    let st_prev = Arc::clone(&state);
    ui.on_previous(move || {
        let ui = match ui_prev.upgrade() { Some(u) => u, None => return };
        let st = Arc::clone(&st_prev);
        let tracks = st.tracks.lock().unwrap().clone();
        let queue = st.queue.lock().unwrap().clone();
        let current = *st.active.lock().unwrap();
        let idx = queue
            .iter()
            .position(|e| Some(e.queue_entry_id) == current)
            .map(|i| i.saturating_sub(1))
            .unwrap_or(usize::MAX);
        if let Some(e) = queue.get(idx).or_else(|| queue.first()) {
            if let Some(t) = tracks.iter().find(|t| t.id == e.track_id) {
                start_playback(&st, &ui, t, e.queue_entry_id);
            }
        }
    });

    // ---- seek ----
    // Restart the active session and discard the head until the target, so the
    // first audio heard is the seek position. The slider is a fraction of the
    // known duration; when the duration is unknown the seek is ignored.
    let st_seek = Arc::clone(&state);
    ui.on_seek(move |pct: f32| {
        let st = Arc::clone(&st_seek);
        let token = *st.active.lock().unwrap();
        let dur = st.player.get_duration_secs().unwrap_or(0);
        if let Some(token) = token {
            if dur > 0 {
                let secs = ((pct.clamp(0.0, 1.0)) * dur as f32) as u64;
                st.player.seek(token, secs);
            }
        }
    });

    // ---- volume ----
    let ui_vol = ui.as_weak();
    let st_vol = Arc::clone(&state);
    ui.on_set_volume(move |v: f32| {
        if let Some(ui) = ui_vol.upgrade() {
            ui.set_volume(v);
        }
        // v is 0.0..=1.0 from the slider; the player wants 0..=100 percent.
        st_vol.player.set_volume((v * 100.0).round() as u32);
    });

    // ---- equalizer presets ----
    let ui_eq = ui.as_weak();
    let st_eq = Arc::clone(&state);
    ui.on_set_eq_preset(move |name: slint::SharedString| {
        if let Some(ui) = ui_eq.upgrade() {
            ui.set_eq_preset(name.to_string().as_str().into());
        }
        st_eq.player.set_tuning(preset_for(&name.to_string()));
    });

    // ---- connector hooks: Discord presence, Spotify/YouTube lookups ----
    // Discord: connect to the local IPC socket and store the client so the
    // polling loop can refresh the activity with the playing track.
    let ui_dc = ui.as_weak();
    let st_dc = Arc::clone(&state);
    ui.on_connect_discord(move || {
        let st = Arc::clone(&st_dc);
        let ui_weak = ui_dc.clone();
        std::thread::spawn(move || {
            let runtime = std::env::var_os("XDG_RUNTIME_DIR")
                .unwrap_or_else(|| "/tmp".into());
            let mut connected = None;
            for idx in 0..16 {
                let path = format!("{}/discord-ipc-{idx}", runtime.to_string_lossy());
                if !std::path::Path::new(&path).exists() {
                    continue;
                }
                match raptor_core::discord::connect_and_handshake(
                    &path,
                    &discord_client_id(),
                    std::process::id(),
                ) {
                    Ok(client) => {
                        connected = Some(client);
                        break;
                    }
                    Err(_) => continue,
                }
            }
            let mut slot = st.discord.lock().unwrap();
            match connected {
                Some(mut client) => {
                    let _ = client.set_activity("Raptor Music", Some("in the player"));
                    *slot = Some(client);
                    if let Some(ui) = ui_weak.upgrade() {
                        ui.set_connector_status("Discord: connected".into());
                    }
                }
                None => {
                    if let Some(ui) = ui_weak.upgrade() {
                        ui.set_connector_status("Discord: not running (or not authorized)".into());
                    }
                }
            }
        });
    });

    // Spotify: log in (or reuse a session) and verify the token.
    let ui_sp = ui.as_weak();
    let st_sp = Arc::clone(&state);
    ui.on_login_spotify(move || {
        let st = Arc::clone(&st_sp);
        let ui_weak = ui_sp.clone();
        std::thread::spawn(move || {
            let result = ensure_spotify_client(&st.spotify);
            match result {
                Ok(client) => match client.search("test", "track", 1) {
                    Ok(_) => {
                        if let Some(ui) = ui_weak.upgrade() {
                            ui.set_connector_status("Spotify: logged in".into());
                            ui.set_spotify_connected(true);
                        }
                    }
                    Err(e) => {
                        if let Some(ui) = ui_weak.upgrade() {
                            ui.set_connector_status(format!("Spotify: {e}").into());
                        }
                    }
                },
                Err(e) => {
                    if let Some(ui) = ui_weak.upgrade() {
                        ui.set_connector_status(format!("Spotify: {e}").into());
                    }
                }
            }
        });
    });

    // ---- search category tabs: re-filter the stored unified results ----
    let ui_cat = ui.as_weak();
    let st_cat = Arc::clone(&state);
    ui.on_set_search_category(move |category: slint::SharedString| {
        let ui = match ui_cat.upgrade() { Some(u) => u, None => return };
        let st = Arc::clone(&st_cat);
        let category = category.to_string();
        ui.set_search_category(category.as_str().into());
        let items = st.search_items.lock().unwrap().clone();
        if items.is_empty() {
            return;
        }
        let (tracks, ids, kinds) = items_to_rows(&items, &category);
        set_track_rows(&ui, &tracks, &ids, &kinds);
    });

    // ---- open an entity row (album/artist/playlist) to load its tracks ----
    let ui_open = ui.as_weak();
    let st_open = Arc::clone(&state);
    ui.on_open_item(move |row: i32| {
        let ui = match ui_open.upgrade() { Some(u) => u, None => return };
        let st = Arc::clone(&st_open);
        let row = row.max(0) as usize;
        let items = st.search_items.lock().unwrap().clone();
        let category = ui.get_search_category().to_string();
        let (tracks, ids, kinds) = items_to_rows(&items, &category);
        let Some(entity_id) = ids.get(row).filter(|id| !id.is_empty()).cloned() else { return };
        let kind = kinds.get(row).cloned().unwrap_or_default();
        // Fetch the entity's tracks and show them (songs category).
        let client = match st.spotify.lock().unwrap().as_ref() {
            Some(c) if c.is_connected() => c.clone(),
            _ => {
                ui.set_search_status("Log in to Spotify to open albums/artists/playlists".into());
                return;
            }
        };
        let ui_weak = ui.as_weak();
        let st2 = Arc::clone(&st);
        std::thread::spawn(move || {
            let ui = match ui_weak.upgrade() { Some(u) => u, None => return };
            let result: Result<Vec<SearchHit>, raptor_core::providers::ProviderError> = match kind.as_str() {
                "album" => client.album_tracks(&entity_id),
                "playlist" => client.playlist_tracks(&entity_id),
                "artist" => {
                    // Artist: resolve their top tracks via a filtered search.
                    match client.search(&format!("artist:{}", entity_id), "track", 50) {
                        Ok(json) => {
                            let mut hits = Vec::new();
                            if let Some(arr) = json.pointer("/tracks/items").and_then(|t| t.as_array()) {
                                for t in arr {
                                    let title = t.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string();
                                    let artist = t.pointer("/artists/0/name").and_then(|x| x.as_str()).unwrap_or("").to_string();
                                    let uri = t.get("uri").and_then(|x| x.as_str()).unwrap_or("").to_string();
                                    if !uri.is_empty() {
                                        hits.push(SearchHit::new(title, artist, uri));
                                    }
                                }
                            }
                            Ok(hits)
                        }
                        Err(e) => Err(e),
                    }
                }
                _ => Ok(Vec::new()),
            };
            match result {
                Ok(hits) => {
                    let tracks: Vec<Track> = hits
                        .iter()
                        .map(|h| raptor_core::providers::track_from_hit("spotify", h))
                        .collect();
                    set_track_rows(&ui, &tracks, &[], &[]);
                    ui.set_search_status(
                        format!("{} track(s) from {}:", tracks.len(), kind).as_str().into(),
                    );
                    // Persist them into the library so they're playable/queueable.
                    if let Ok(mut db) = st2.db.lock() {
                        for t in &tracks {
                            let _ = db.upsert_track(t);
                        }
                    }
                }
                Err(e) => ui.set_search_status(format!("failed to open {}: {e}", kind).as_str().into()),
            }
        });
    });

    // ---- tabs: switch the visible pane ----
    let ui_tab = ui.as_weak();
    ui.on_set_tab(move |tab: slint::SharedString| {
        if let Some(ui) = ui_tab.upgrade() {
            ui.set_active_tab(tab.to_string().as_str().into());
        }
    });

    // ---- fullscreen toggle (button; F11 can be added by the window manager) ----
    let ui_fs = ui.as_weak();
    let fs_state = Mutex::new(false);
    ui.on_toggle_fullscreen(move || {
        if let Some(ui) = ui_fs.upgrade() {
            let mut flag = fs_state.lock().unwrap();
            *flag = !*flag;
            ui.window().set_fullscreen(*flag);
        }
    });

    // ---- polling thread: push player state into the UI ----
    let ui_poll = ui.as_weak();
    let st_poll = Arc::clone(&state);
    std::thread::spawn(move || loop {
        std::thread::sleep(std::time::Duration::from_millis(250));
        let ui = match ui_poll.upgrade() { Some(u) => u, None => break };
        let st = Arc::clone(&st_poll);
        let events = st.player.poll_events();
        let mut playing = ui.get_playing();
        let pos_secs = st.player.get_position_secs() as f64;
        let dur_secs = st.player.get_duration_secs().map(|d| d as f64).unwrap_or(0.0);
        let vol = st.player.get_volume();
        ui.set_volume(vol as f32 / 100.0);

        for ev in events {
            match ev {
                PlayerEvent::SessionStarted { track_id, .. } => {
                    if let Ok(tracks) = st.tracks.lock() {
                        if let Some(t) = tracks.iter().find(|t| t.id == track_id) {
                            ui.set_now_title(t.title.as_str().into());
                            ui.set_now_artist(t.artist.as_str().into());
                            ui.set_now_album(t.album.as_deref().unwrap_or("").into());
                            // Refresh Discord presence with the new track.
                            if let Ok(mut d) = st.discord.lock() {
                                if let Some(client) = d.as_mut() {
                                    let _ = client.set_activity(
                                        &t.title,
                                        Some(&format!("by {}", t.artist)),
                                    );
                                }
                            }
                        }
                    }
                    playing = true;
                }
                PlayerEvent::Paused { .. } => playing = false,
                PlayerEvent::Resumed { .. } => playing = true,
                PlayerEvent::PlaybackFailed { error_message, .. } => {
                    ui.set_now_title("Error".into());
                    ui.set_now_artist(error_message.as_str().into());
                    playing = false;
                }
                PlayerEvent::Stopped { .. } | PlayerEvent::SessionTerminated { .. } => {
                    playing = false;
                }
                PlayerEvent::NaturalEof { queue_entry_id, .. } => {
                    let queue = st.queue.lock().unwrap().clone();
                    let tracks = st.tracks.lock().unwrap().clone();
                    let idx = queue
                        .iter()
                        .position(|e| e.queue_entry_id == queue_entry_id)
                        .map(|i| i + 1)
                        .unwrap_or(0);
                    if let Some(next) = queue.get(idx).or_else(|| queue.first()) {
                        if let Some(t) = tracks.iter().find(|t| t.id == next.track_id) {
                            start_playback(&st, &ui, t, next.queue_entry_id);
                            playing = ui.get_playing();
                            continue;
                        }
                    }
                    playing = false;
                }
            }
        }

        ui.set_playing(playing);
        if dur_secs > 0.0 {
            ui.set_progress(((pos_secs / dur_secs) * 100.0) as f32);
            ui.set_position_label(fmt_time(pos_secs as u64).as_str().into());
            ui.set_duration_label(fmt_time(dur_secs as u64).as_str().into());
        }
    });

    ui.run()?;
    Ok(())
}

fn import_folder(folder: &Path, db: &mut LibraryDatabase) {
    fn walk(dir: &Path, db: &mut LibraryDatabase) {
        let entries = match std::fs::read_dir(dir) {
            Ok(e) => e,
            Err(_) => return,
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                walk(&path, db);
            } else if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
                let ext = ext.to_lowercase();
                if matches!(ext.as_str(), "flac" | "mp3" | "wav" | "ogg" | "m4a") {
                    if let Ok(meta) = AudioDecoder::extract_metadata(&path) {
                        let id = LibraryDatabase::generate_stable_track_id(&path, "local");
                        let track = Track {
                            id,
                            title: meta.title,
                            artist: meta.artist,
                            album: meta.album,
                            duration_secs: meta.duration_secs,
                            source: PlaybackSource::LocalFile { path: path.clone() },
                        };
                        let _ = db.upsert_track(&track);
                    }
                }
            }
        }
    }
    walk(folder, db);
}