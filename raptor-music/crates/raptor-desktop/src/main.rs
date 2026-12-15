#![allow(dead_code)]

use raptor_audio::player::AudioPlayer;
use raptor_audio::decoder::AudioDecoder;
use raptor_core::models::{AudioTuning, PlaybackSource, PlayerEvent, Track};
use raptor_library::{LibraryDatabase, QueueEntry};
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
}

fn fmt_time(secs: u64) -> String {
    format!("{}:{:02}", secs / 60, secs % 60)
}

fn set_track_rows(ui: &App, tracks: &[Track]) {
    let titles: Vec<slint::SharedString> = tracks.iter().map(|t| t.title.as_str().into()).collect();
    ui.set_track_rows(slint::ModelRc::new(slint::VecModel::from(titles)));
}

fn preset_for(name: &str) -> AudioTuning {
    match name {
        "flat" => AudioTuning::preset_flat(),
        "vinyl" => AudioTuning::preset_vinyl(),
        "rock" => AudioTuning::preset_rock(),
        _ => AudioTuning::preset_spotify(),
    }
}

fn pick_track(st: &AppState) -> Option<(Track, Uuid)> {
    let tracks = st.tracks.lock().ok()?;
    let queue = st.queue.lock().ok()?;
    // Prefer the first queue entry, else the first library track.
    if let Some(e) = queue.first() {
        if let Some(t) = tracks.iter().find(|t| t.id == e.track_id) {
            return Some((t.clone(), e.queue_entry_id));
        }
    }
    tracks.first().map(|t| (t.clone(), Uuid::new_v4()))
}

fn start_playback(
    st: &Arc<AppState>,
    ui: &App,
    track: &Track,
    queue_entry_id: Uuid,
) {
    let source = match &track.source {
        PlaybackSource::LocalFile { path } => PlaybackSource::LocalFile { path: path.clone() },
        other => other.clone(),
    };
    let token = Uuid::new_v4();
    ui.set_now_title(track.title.as_str().into());
    ui.set_now_artist(track.artist.as_str().into());
    ui.set_playing(true);
    if let Some(d) = track.duration_secs {
        let _ = d;
    }
    if let Err(e) = st.player.play(source, track.id, queue_entry_id, token) {
        ui.set_now_title("Error".into());
        ui.set_now_artist(e.as_str().into());
    } else {
        if let Ok(mut g) = st.active.lock() {
            *g = Some(token);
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
    });

    let ui = App::new()?;
    ui.set_now_title("Nothing playing".into());
    ui.set_now_artist("".into());
    ui.set_playing(false);
    ui.set_volume(0.8);
    ui.set_progress(0.0);
    set_track_rows(&ui, &tracks);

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
                set_track_rows(&ui, &updated);
            }
        });
    });
    let ui_play = ui.as_weak();
    let st_play = Arc::clone(&state);
    ui.on_play_row(move |title: slint::SharedString| {
        let ui = match ui_play.upgrade() { Some(u) => u, None => return };
        let st = Arc::clone(&st_play);
        let title = title.to_string();
        let tracks = st.tracks.lock().unwrap().clone();
        let queue = st.queue.lock().unwrap().clone();
        let matched = tracks
            .iter()
            .find(|t| t.title == title)
            .or_else(|| tracks.first());
        if let Some(track) = matched {
            let entry_id = queue
                .first()
                .map(|e| e.queue_entry_id)
                .unwrap_or_else(Uuid::new_v4);
            start_playback(&st, &ui, track, entry_id);
        }
    });

    // ---- search ----
    let ui_search = ui.as_weak();
    let st_search = Arc::clone(&state);
    ui.on_search(move |query: slint::SharedString| {
        let ui = match ui_search.upgrade() { Some(u) => u, None => return };
        let st = Arc::clone(&st_search);
        let query = query.to_string();
        let tracks = st.tracks.lock().unwrap().clone();
        let q = query.to_lowercase();
        let filtered: Vec<&Track> = if q.is_empty() {
            tracks.iter().collect()
        } else {
            tracks
                .iter()
                .filter(|t| {
                    t.title.to_lowercase().contains(&q)
                        || t.artist.to_lowercase().contains(&q)
                        || t.album.as_deref().unwrap_or("").to_lowercase().contains(&q)
                })
                .collect()
        };
        let titles: Vec<slint::SharedString> = filtered
            .iter()
            .map(|t| t.title.as_str().into())
            .collect();
        ui.set_track_rows(slint::ModelRc::new(slint::VecModel::from(titles)));
        ui.set_search_status(format!("{} result(s)", filtered.len()).as_str().into());
    });

    // ---- play / pause ----
    let ui_toggle = ui.as_weak();
    let st_toggle = Arc::clone(&state);
    ui.on_toggle_play(move || {
        let ui = match ui_toggle.upgrade() { Some(u) => u, None => return };
        let st = Arc::clone(&st_toggle);
        let active = *st.active.lock().unwrap();
        if ui.get_playing() {
            if let Some(token) = active {
                st.player.pause(token);
            }
            ui.set_playing(false);
        } else {
            if let Some((track, entry_id)) = pick_track(&st) {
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
        let current_entry = queue
            .iter()
            .find(|e| Some(e.queue_entry_id) == current);
        let idx = current_entry
            .map(|e| queue.iter().position(|x| x.queue_entry_id == e.queue_entry_id).unwrap_or(0))
            .unwrap_or(usize::MAX);
        let next = queue.get(idx + 1).or_else(|| queue.first());
        if let Some(e) = next {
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
        if let Some(e) = queue.first() {
            if let Some(t) = tracks.iter().find(|t| t.id == e.track_id) {
                start_playback(&st, &ui, t, e.queue_entry_id);
            }
        }
    });

    // ---- seek ----
    // Seeking restarts at the offset in a fuller build; for now the slider is inert.
    ui.on_seek(move |_pct: f32| {
        let _ = _pct;
    });

    // ---- volume ----
    let ui_vol = ui.as_weak();
    ui.on_set_volume(move |v: f32| {
        if let Some(ui) = ui_vol.upgrade() {
            ui.set_volume(v);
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

        for ev in events {
            match ev {
                PlayerEvent::SessionStarted { track_id, .. } => {
                    if let Ok(tracks) = st.tracks.lock() {
                        if let Some(t) = tracks.iter().find(|t| t.id == track_id) {
                            ui.set_now_title(t.title.as_str().into());
                            ui.set_now_artist(t.artist.as_str().into());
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
                    // Advance to the next queue entry on natural end.
                    let queue = st.queue.lock().unwrap().clone();
                    let tracks = st.tracks.lock().unwrap().clone();
                    let idx = queue.iter().position(|e| e.queue_entry_id == queue_entry_id).unwrap_or(usize::MAX);
                    if let Some(next) = queue.get(idx + 1).or_else(|| queue.first()) {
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
