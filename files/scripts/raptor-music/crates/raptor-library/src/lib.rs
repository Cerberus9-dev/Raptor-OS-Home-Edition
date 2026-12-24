use raptor_core::models::{AudioSourceKind, PlaybackAccess, PlaybackSource, PlaybackTarget, Track, UnifiedTrack};
use rusqlite::{params, Connection, OptionalExtension};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use uuid::Uuid;
use thiserror::Error;
use sha2::{Sha256, Digest};

#[derive(Error, Debug)]
pub enum LibraryError {
    #[error("Database error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("UUID parse error: {0}")]
    Uuid(#[from] uuid::Error),
    #[error("Migration error: {0}")]
    Migration(String),
    #[error("Validation error: {0}")]
    Validation(String),
}

#[derive(Debug, Clone, PartialEq)]
pub struct QueueEntry {
    pub queue_entry_id: Uuid,
    pub track_id: Uuid,
    pub position: i32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportedProfileRecord {
    pub id: Uuid,
    pub provider: String,
    pub display_name: Option<String>,
    pub username: Option<String>,
    pub imported_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Playlist {
    pub id: Uuid,
    pub name: String,
    pub description: Option<String>,
    /// Optional user-supplied cover, stored as an absolute path to a copy in
    /// Raptor Music's own data directory. `None` keeps the generated card.
    pub artwork_path: Option<String>,
}

fn provider_source_kind(provider_id: &str) -> AudioSourceKind {
    match provider_id {
        "spotify" => AudioSourceKind::Spotify,
        "youtube" => AudioSourceKind::YouTube,
        "bandcamp" => AudioSourceKind::Bandcamp,
        "apple_music" => AudioSourceKind::AppleMusic,
        "audius" => AudioSourceKind::Audius,
        "jamendo" => AudioSourceKind::Jamendo,
        "soundcloud" => AudioSourceKind::SoundCloud,
        "tidal" => AudioSourceKind::Tidal,
        "musicbrainz" => AudioSourceKind::MusicBrainz,
        "local" => AudioSourceKind::Local,
        _ => AudioSourceKind::Other,
    }
}

pub fn normalize_legacy_track(track: &Track) -> UnifiedTrack {
    let (source, source_track_id, access, target) = match &track.source {
        PlaybackSource::LocalFile { path } => (
            AudioSourceKind::Local,
            path.to_string_lossy().into_owned(),
            PlaybackAccess::DirectStream,
            PlaybackTarget::Native(track.source.clone()),
        ),
        PlaybackSource::RemoteStream { provider_id, provider_track_id } => {
            let kind = provider_source_kind(provider_id);
            match provider_id.as_str() {
                "youtube" => (
                    kind,
                    provider_track_id.clone(),
                    PlaybackAccess::EmbeddedPlayer,
                    PlaybackTarget::EmbeddedPlayer {
                        provider_id: "youtube".into(),
                        content_id: provider_track_id.clone(),
                    },
                ),
                "bandcamp" => (
                    kind,
                    provider_track_id.clone(),
                    PlaybackAccess::EmbeddedPlayer,
                    PlaybackTarget::EmbeddedPlayer {
                        provider_id: "bandcamp".into(),
                        content_id: format!(
                            "https://bandcamp.com/EmbeddedPlayer/track={provider_track_id}/size=large/bgcol=333333/linkcol=0f91ff/tracklist=false/transparent=true/"
                        ),
                    },
                ),
                "spotify" => (
                    kind,
                    provider_track_id.clone(),
                    PlaybackAccess::ExternalHandoff,
                    PlaybackTarget::ExternalHandoff {
                        url: format!("https://open.spotify.com/track/{provider_track_id}"),
                    },
                ),
                "apple_music" => (
                    kind,
                    provider_track_id.clone(),
                    PlaybackAccess::PreviewOnly,
                    PlaybackTarget::Native(track.source.clone()),
                ),
                _ => (
                    kind,
                    provider_track_id.clone(),
                    PlaybackAccess::DirectStream,
                    PlaybackTarget::Native(track.source.clone()),
                ),
            }
        }
        PlaybackSource::Unknown { raw_type } => {
            if let Some(url) = raw_type.strip_prefix("external-handoff:") {
                (
                    AudioSourceKind::Spotify,
                    track.id.to_string(),
                    PlaybackAccess::ExternalHandoff,
                    PlaybackTarget::ExternalHandoff { url: url.to_owned() },
                )
            } else {
                (
                    AudioSourceKind::Other,
                    track.id.to_string(),
                    PlaybackAccess::Unavailable,
                    PlaybackTarget::Unavailable,
                )
            }
        }
    };

    UnifiedTrack {
        id: track.id,
        source,
        source_track_id,
        title: track.title.clone(),
        artists: track.artist.split(", ").map(str::to_owned).filter(|artist| !artist.is_empty()).collect(),
        album: track.album.clone(),
        artwork_url: None,
        duration_secs: track.duration_secs,
        isrc: None,
        access,
        target,
    }
}

pub struct LibraryDatabase {
    pub conn: Connection,
}

impl LibraryDatabase {
    pub fn new(path: impl AsRef<Path>) -> Result<Self, LibraryError> {
        let conn = Connection::open(path)?;
        conn.execute("PRAGMA foreign_keys = ON;", [])?;
        let mut db = Self { conn };
        db.run_migrations()?;
        Ok(db)
    }

    pub fn run_migrations(&mut self) -> Result<(), LibraryError> {
        let tx = self.conn.transaction()?;

        tx.execute(
            r#"
            CREATE TABLE IF NOT EXISTS schema_migrations (
                version INTEGER PRIMARY KEY NOT NULL,
                applied_at DATETIME DEFAULT CURRENT_TIMESTAMP
            );
            "#,
            [],
        )?;

        let current_version: i32 = tx.query_row(
            "SELECT COALESCE(MAX(version), 0) FROM schema_migrations",
            [],
            |row| row.get(0),
        )?;

        if current_version < 1 {
            tx.execute_batch(
                r#"
                CREATE TABLE IF NOT EXISTS tracks (
                    id TEXT PRIMARY KEY NOT NULL,
                    title TEXT NOT NULL,
                    artist TEXT NOT NULL,
                    album TEXT,
                    duration_secs INTEGER,
                    source_type TEXT NOT NULL,
                    source_uri TEXT,
                    provider_id TEXT,
                    provider_track_id TEXT,
                    created_at DATETIME DEFAULT CURRENT_TIMESTAMP
                );

                CREATE TABLE IF NOT EXISTS playlists (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    description TEXT,
                    created_at DATETIME DEFAULT CURRENT_TIMESTAMP
                );

                CREATE TABLE IF NOT EXISTS playlist_tracks (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    playlist_id TEXT NOT NULL,
                    track_id TEXT NOT NULL,
                    position INTEGER NOT NULL,
                    FOREIGN KEY(playlist_id) REFERENCES playlists(id) ON DELETE CASCADE,
                    FOREIGN KEY(track_id) REFERENCES tracks(id) ON DELETE CASCADE
                );

                CREATE TABLE IF NOT EXISTS persistent_queue (
                    queue_entry_id TEXT PRIMARY KEY NOT NULL,
                    track_id TEXT NOT NULL,
                    position INTEGER NOT NULL DEFAULT 0,
                    FOREIGN KEY(track_id) REFERENCES tracks(id) ON DELETE CASCADE
                );

                CREATE TABLE IF NOT EXISTS playback_state_persistence (
                    key TEXT PRIMARY KEY NOT NULL,
                    value TEXT NOT NULL
                );
                "#,
            )?;
            tx.execute("INSERT INTO schema_migrations (version) VALUES (1)", [])?;
        }

        if current_version < 2 {
            let has_col = |tx: &rusqlite::Transaction, col: &str| -> Result<bool, rusqlite::Error> {
                let count: i32 = tx.query_row(
                    &format!("SELECT COUNT(*) FROM pragma_table_info('tracks') WHERE name='{}'", col),
                    [],
                    |row| row.get(0),
                )?;
                Ok(count > 0)
            };

            if !has_col(&tx, "provider_id")? {
                tx.execute("ALTER TABLE tracks ADD COLUMN provider_id TEXT", [])?;
            }
            if !has_col(&tx, "provider_track_id")? {
                tx.execute("ALTER TABLE tracks ADD COLUMN provider_track_id TEXT", [])?;
            }
            if !has_col(&tx, "created_at")? {
                tx.execute("ALTER TABLE tracks ADD COLUMN created_at TEXT", [])?;
                tx.execute("UPDATE tracks SET created_at = datetime('now') WHERE created_at IS NULL", [])?;
            }

            let has_q_entry_id = tx.query_row(
                "SELECT COUNT(*) FROM pragma_table_info('persistent_queue') WHERE name='queue_entry_id'",
                [],
                |row| row.get::<_, i32>(0),
            )? > 0;

            if !has_q_entry_id {
                tx.execute_batch(
                    r#"
                    CREATE TABLE persistent_queue_new (
                        queue_entry_id TEXT PRIMARY KEY NOT NULL,
                        track_id TEXT NOT NULL,
                        position INTEGER NOT NULL DEFAULT 0,
                        FOREIGN KEY(track_id) REFERENCES tracks(id) ON DELETE CASCADE
                    );
                    INSERT INTO persistent_queue_new (queue_entry_id, track_id, position)
                    SELECT lower(hex(randomblob(4)) || '-' || hex(randomblob(2)) || '-4' || substr(hex(randomblob(2)),2) || '-' || substr('89ab',abs(random()) % 4 + 1,1) || substr(hex(randomblob(2)),2) || '-' || hex(randomblob(6))), track_id, position FROM persistent_queue ORDER BY position ASC, rowid ASC;
                    DROP TABLE persistent_queue;
                    ALTER TABLE persistent_queue_new RENAME TO persistent_queue;
                    "#,
                )?;
            }

            // This migration creates two indexes. execute() accepts one SQL
            // statement; execute_batch() is required for the pair. Keeping both
            // statements inside the migration transaction makes the migration
            // atomic and allows a fresh database to finish initialization.
            tx.execute_batch(
                r#"
                CREATE UNIQUE INDEX IF NOT EXISTS idx_tracks_local
                ON tracks(source_type, source_uri)
                WHERE source_type = 'local' AND source_uri IS NOT NULL;

                CREATE UNIQUE INDEX IF NOT EXISTS idx_tracks_remote
                ON tracks(source_type, provider_id, provider_track_id)
                WHERE source_type = 'remote'
                  AND provider_id IS NOT NULL
                  AND provider_track_id IS NOT NULL;
                "#,
            )?;

            tx.execute("INSERT INTO schema_migrations (version) VALUES (2)", [])?;
        }

        if current_version < 3 {
            tx.execute_batch(
                r#"
                CREATE TABLE IF NOT EXISTS imported_profiles (
                    id TEXT PRIMARY KEY NOT NULL,
                    provider TEXT NOT NULL,
                    display_name TEXT,
                    username TEXT,
                    payload_json TEXT NOT NULL,
                    imported_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    UNIQUE(provider, username)
                );
                CREATE INDEX IF NOT EXISTS idx_imported_profiles_provider
                    ON imported_profiles(provider, imported_at DESC);
                "#,
            )?;
            tx.execute("INSERT INTO schema_migrations (version) VALUES (3)", [])?;
        }

        if current_version < 4 {
            let has_unified_json: i32 = tx.query_row(
                "SELECT COUNT(*) FROM pragma_table_info('tracks') WHERE name='unified_json'",
                [],
                |row| row.get(0),
            )?;
            if has_unified_json == 0 {
                tx.execute("ALTER TABLE tracks ADD COLUMN unified_json TEXT", [])?;
            }
            tx.execute("INSERT INTO schema_migrations (version) VALUES (4)", [])?;
        }

        if current_version < 5 {
            // A legacy database can predate the playlist tables. Recreate them
            // if needed before indexing the count lookup.
            tx.execute_batch(
                r#"
                CREATE TABLE IF NOT EXISTS playlists (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    description TEXT,
                    created_at DATETIME DEFAULT CURRENT_TIMESTAMP
                );

                CREATE TABLE IF NOT EXISTS playlist_tracks (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    playlist_id TEXT NOT NULL,
                    track_id TEXT NOT NULL,
                    position INTEGER NOT NULL,
                    FOREIGN KEY(playlist_id) REFERENCES playlists(id) ON DELETE CASCADE,
                    FOREIGN KEY(track_id) REFERENCES tracks(id) ON DELETE CASCADE
                );

                CREATE INDEX IF NOT EXISTS idx_playlist_tracks_playlist
                    ON playlist_tracks(playlist_id);
                "#,
            )?;
            tx.execute("INSERT INTO schema_migrations (version) VALUES (5)", [])?;
        }

        if current_version < 6 {
            // Playlist covers are optional and additive: a library created by
            // an older release keeps its playlists and rows, and only gains
            // the column. The image itself is copied into Raptor Music's data
            // directory, never referenced from the user's original folder.
            let has_artwork: i32 = tx.query_row(
                "SELECT COUNT(*) FROM pragma_table_info('playlists') WHERE name='artwork_path'",
                [],
                |row| row.get(0),
            )?;
            if has_artwork == 0 {
                tx.execute("ALTER TABLE playlists ADD COLUMN artwork_path TEXT", [])?;
            }
            tx.execute("INSERT INTO schema_migrations (version) VALUES (6)", [])?;
        }

        tx.commit()?;
        Ok(())
    }

    /// Persist an explicitly confirmed imported profile as an isolated JSON
    /// document. Imported data never enters the native tracks/playlists tables.
    pub fn save_imported_profile(
        &self,
        provider: &str,
        display_name: Option<&str>,
        username: Option<&str>,
        payload_json: &str,
    ) -> Result<Uuid, LibraryError> {
        let provider = provider.trim();
        if provider.is_empty() || payload_json.trim().is_empty() {
            return Err(LibraryError::Validation("Imported profile provider and data are required".into()));
        }
        let id = Uuid::new_v4();
        if let Some(username) = username.map(str::trim).filter(|value| !value.is_empty()) {
            self.conn.execute(
                r#"INSERT INTO imported_profiles (id, provider, display_name, username, payload_json)
                   VALUES (?1, ?2, ?3, ?4, ?5)
                   ON CONFLICT(provider, username) DO UPDATE SET
                     display_name = excluded.display_name,
                     payload_json = excluded.payload_json,
                     updated_at = CURRENT_TIMESTAMP"#,
                params![id.to_string(), provider, display_name, username, payload_json],
            )?;
            let stored_id: String = self.conn.query_row(
                "SELECT id FROM imported_profiles WHERE provider = ?1 AND username = ?2",
                params![provider, username], |row| row.get(0),
            )?;
            Ok(Uuid::parse_str(&stored_id)?)
        } else {
            // Exports without an account username cannot be safely matched to
            // an existing profile. Keep each import distinct rather than
            // accidentally returning or overwriting another anonymous row.
            self.conn.execute(
                "INSERT INTO imported_profiles (id, provider, display_name, username, payload_json) VALUES (?1, ?2, ?3, NULL, ?4)",
                params![id.to_string(), provider, display_name, payload_json],
            )?;
            Ok(id)
        }
    }

    pub fn get_imported_profiles(&self) -> Result<Vec<ImportedProfileRecord>, LibraryError> {
        let mut stmt = self.conn.prepare(
            "SELECT id, provider, display_name, username, imported_at FROM imported_profiles ORDER BY updated_at DESC, id"
        )?;
        let rows = stmt.query_map([], |row| Ok((
            row.get::<_, String>(0)?, row.get::<_, String>(1)?,
            row.get::<_, Option<String>>(2)?, row.get::<_, Option<String>>(3)?,
            row.get::<_, String>(4)?,
        )))?;
        let mut profiles = Vec::new();
        for row in rows {
            let (id, provider, display_name, username, imported_at) = row?;
            profiles.push(ImportedProfileRecord { id: Uuid::parse_str(&id)?, provider, display_name, username, imported_at });
        }
        Ok(profiles)
    }

    pub fn get_imported_profile_payload(&self, id: Uuid) -> Result<Option<String>, LibraryError> {
        let mut stmt = self.conn.prepare("SELECT payload_json FROM imported_profiles WHERE id = ?1")?;
        let mut rows = stmt.query([id.to_string()])?;
        Ok(match rows.next()? { Some(row) => Some(row.get(0)?), None => None })
    }

    pub fn delete_imported_profile(&self, id: Uuid) -> Result<(), LibraryError> {
        self.conn.execute("DELETE FROM imported_profiles WHERE id = ?1", [id.to_string()])?;
        Ok(())
    }

    pub fn generate_stable_track_id(path: &Path, source_type: &str) -> Uuid {
        let canonical_path = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
        let path_bytes = canonical_path.to_string_lossy().into_owned();
        
        let mut hasher = Sha256::new();
        hasher.update(source_type.as_bytes());
        hasher.update(b":");
        hasher.update(path_bytes.as_bytes());
        let result = hasher.finalize();

        let mut bytes = [0u8; 16];
        bytes.copy_from_slice(&result[0..16]);
        bytes[6] = (bytes[6] & 0x0f) | 0x40;
        bytes[8] = (bytes[8] & 0x3f) | 0x80;

        Uuid::from_bytes(bytes)
    }

    pub fn upsert_track(&self, track: &Track) -> Result<(), LibraryError> {
        match &track.source {
            PlaybackSource::LocalFile { path } => {
                let canon = std::fs::canonicalize(path).unwrap_or_else(|_| path.clone());
                let source_uri = canon.to_string_lossy().to_string();
                self.conn.execute(
                    r#"
                    INSERT INTO tracks (id, title, artist, album, duration_secs, source_type, source_uri, provider_id, provider_track_id)
                    VALUES (?1, ?2, ?3, ?4, ?5, 'local', ?6, NULL, NULL)
                    ON CONFLICT(source_type, source_uri) WHERE source_type = 'local' AND source_uri IS NOT NULL DO UPDATE SET
                        title = excluded.title,
                        artist = excluded.artist,
                        album = excluded.album,
                        duration_secs = excluded.duration_secs
                    "#,
                    params![
                        track.id.to_string(),
                        track.title,
                        track.artist,
                        track.album,
                        track.duration_secs,
                        source_uri
                    ],
                )?;
            }
            PlaybackSource::RemoteStream { provider_id, provider_track_id } => {
                self.conn.execute(
                    r#"
                    INSERT INTO tracks (id, title, artist, album, duration_secs, source_type, source_uri, provider_id, provider_track_id)
                    VALUES (?1, ?2, ?3, ?4, ?5, 'remote', NULL, ?6, ?7)
                    ON CONFLICT(source_type, provider_id, provider_track_id) WHERE source_type = 'remote' AND provider_id IS NOT NULL AND provider_track_id IS NOT NULL DO UPDATE SET
                        title = excluded.title,
                        artist = excluded.artist,
                        album = excluded.album,
                        duration_secs = excluded.duration_secs
                    "#,
                    params![
                        track.id.to_string(),
                        track.title,
                        track.artist,
                        track.album,
                        track.duration_secs,
                        provider_id,
                        provider_track_id
                    ],
                )?;
            }
            PlaybackSource::Unknown { raw_type } => {
                self.conn.execute(
                    r#"
                    INSERT INTO tracks (id, title, artist, album, duration_secs, source_type, source_uri, provider_id, provider_track_id)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6, NULL, NULL, NULL)
                    ON CONFLICT(id) DO UPDATE SET
                        title = excluded.title,
                        artist = excluded.artist
                    "#,
                    params![
                        track.id.to_string(),
                        track.title,
                        track.artist,
                        track.album,
                        track.duration_secs,
                        raw_type
                    ],
                )?;
            }
        }
        Ok(())
    }

    pub fn get_all_tracks(&self) -> Result<Vec<Track>, LibraryError> {
        let mut stmt = self.conn.prepare("SELECT id, title, artist, album, duration_secs, source_type, source_uri, provider_id, provider_track_id FROM tracks ORDER BY created_at ASC, id ASC")?;
        let track_iter = stmt.query_map([], |row| {
            let id_str: String = row.get(0)?;
            let title: String = row.get(1)?;
            let artist: String = row.get(2)?;
            let album: Option<String> = row.get(3)?;
            let duration_secs: Option<u64> = row.get(4)?;
            let source_type: String = row.get(5)?;
            let source_uri: Option<String> = row.get(6)?;
            let provider_id: Option<String> = row.get(7)?;
            let provider_track_id: Option<String> = row.get(8)?;

            let source = if source_type == "local" {
                PlaybackSource::LocalFile { path: PathBuf::from(source_uri.unwrap_or_default()) }
            } else if source_type == "remote" {
                PlaybackSource::RemoteStream {
                    provider_id: provider_id.unwrap_or_else(|| "unknown".into()),
                    provider_track_id: provider_track_id.unwrap_or_default(),
                }
            } else {
                PlaybackSource::Unknown { raw_type: source_type }
            };

            // query_map rows are rusqlite::Result, so return the raw string and
            // parse the UUID after the row has been read.
            Ok((id_str, title, artist, album, duration_secs, source))
        })?;

        let mut tracks = Vec::new();
        for row in track_iter {
            let (id_str, title, artist, album, duration_secs, source) = row?;
            let id = Uuid::parse_str(&id_str)?;
            tracks.push(Track {
                id,
                title,
                artist,
                album,
                duration_secs,
                source,
            });
        }
        Ok(tracks)
    }

    /// Persist a normalized track while keeping the legacy columns readable
    /// for existing library versions and playlist foreign keys.
    pub fn upsert_unified_track(&self, track: &UnifiedTrack) -> Result<(), LibraryError> {
        let source = match &track.target {
            PlaybackTarget::Native(source) => source.clone(),
            PlaybackTarget::EmbeddedPlayer { provider_id, .. } => PlaybackSource::RemoteStream {
                provider_id: provider_id.clone(),
                provider_track_id: track.source_track_id.clone(),
            },
            PlaybackTarget::ExternalHandoff { url } => PlaybackSource::Unknown {
                raw_type: format!("external-handoff:{url}"),
            },
            PlaybackTarget::Unavailable => PlaybackSource::Unknown {
                raw_type: "unavailable".into(),
            },
        };
        let legacy = Track {
            id: track.id,
            title: track.title.clone(),
            artist: track.artists.join(", "),
            album: track.album.clone(),
            duration_secs: track.duration_secs,
            source,
        };
        self.upsert_track(&legacy)?;
        let encoded = serde_json::to_string(track)
            .map_err(|error| LibraryError::Validation(format!("Could not serialize normalized track: {error}")))?;
        self.conn.execute(
            "UPDATE tracks SET unified_json = ?1 WHERE id = ?2",
            params![encoded, track.id.to_string()],
        )?;
        Ok(())
    }

    /// Read canonical UnifiedTrack records for the desktop queue.
    /// Older rows are upgraded in memory without losing their stored data.
    pub fn get_all_unified_tracks(&self) -> Result<Vec<UnifiedTrack>, LibraryError> {
        let legacy_tracks = self.get_all_tracks()?;
        let mut normalized = Vec::with_capacity(legacy_tracks.len());
        for legacy in legacy_tracks {
            let encoded: Option<String> = self.conn.query_row(
                "SELECT unified_json FROM tracks WHERE id = ?1",
                [legacy.id.to_string()],
                |row| row.get(0),
            ).optional()?.flatten();

            let track = match encoded {
                Some(json) => serde_json::from_str::<UnifiedTrack>(&json)
                    .unwrap_or_else(|_| normalize_legacy_track(&legacy)),
                None => normalize_legacy_track(&legacy),
            };
            normalized.push(track);
        }
        Ok(normalized)
    }

    pub fn get_unified_track(&self, id: Uuid) -> Result<Option<UnifiedTrack>, LibraryError> {
        Ok(self.get_all_unified_tracks()?.into_iter().find(|track| track.id == id))
    }

    /// Removes a saved track from the library. Playlist entries and queue rows
    /// that reference it are removed by the existing foreign-key cascades.
    /// Returns false when the track was not in the library.
    pub fn remove_unified_track(&self, id: Uuid) -> Result<bool, LibraryError> {
        let deleted = self.conn.execute(
            "DELETE FROM tracks WHERE id = ?1",
            [id.to_string()],
        )?;
        Ok(deleted > 0)
    }

    pub fn create_playlist(&self, name: &str, description: Option<&str>) -> Result<Uuid, LibraryError> {
        let name = name.trim();
        if name.is_empty() {
            return Err(LibraryError::Validation("Playlist name cannot be empty".into()));
        }
        let id = Uuid::new_v4();
        self.conn.execute(
            "INSERT INTO playlists (id, name, description) VALUES (?1, ?2, ?3)",
            params![id.to_string(), name, description],
        )?;
        Ok(id)
    }

    pub fn get_playlists(&self) -> Result<Vec<Playlist>, LibraryError> {
        let mut stmt = self.conn.prepare(
            "SELECT id, name, description, artwork_path FROM playlists \
             ORDER BY created_at ASC, name COLLATE NOCASE ASC"
        )?;
        let rows = stmt.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, Option<String>>(2)?,
                row.get::<_, Option<String>>(3)?,
            ))
        })?;
        let mut playlists = Vec::new();
        for row in rows {
            let (id, name, description, artwork_path) = row?;
            playlists.push(Playlist {
                id: Uuid::parse_str(&id)?,
                name,
                description,
                artwork_path,
            });
        }
        Ok(playlists)
    }

    /// Store or clear a playlist's custom cover. Pass `None` to return to the
    /// generated card without touching the playlist name, description or the
    /// order and contents of its tracks.
    pub fn set_playlist_artwork(
        &self,
        playlist_id: Uuid,
        artwork_path: Option<&str>,
    ) -> Result<(), LibraryError> {
        let updated = self.conn.execute(
            "UPDATE playlists SET artwork_path = ?1 WHERE id = ?2",
            params![artwork_path, playlist_id.to_string()],
        )?;
        if updated == 0 {
            return Err(LibraryError::Validation("Playlist not found".into()));
        }
        Ok(())
    }

    pub fn rename_playlist(&self, playlist_id: Uuid, name: &str) -> Result<(), LibraryError> {
        let name = name.trim();
        if name.is_empty() {
            return Err(LibraryError::Validation("Playlist name cannot be empty".into()));
        }
        self.conn.execute(
            "UPDATE playlists SET name = ?1 WHERE id = ?2",
            params![name, playlist_id.to_string()],
        )?;
        Ok(())
    }

    pub fn delete_playlist(&self, playlist_id: Uuid) -> Result<(), LibraryError> {
        self.conn.execute("DELETE FROM playlists WHERE id = ?1", [playlist_id.to_string()])?;
        Ok(())
    }

    pub fn add_track_to_playlist(&self, playlist_id: Uuid, track_id: Uuid) -> Result<(), LibraryError> {
        let tx = self.conn.unchecked_transaction()?;
        let position: i32 = tx.query_row(
            "SELECT COALESCE(MAX(position) + 1, 0) FROM playlist_tracks WHERE playlist_id = ?1",
            [playlist_id.to_string()],
            |row| row.get(0),
        )?;
        tx.execute(
            "INSERT INTO playlist_tracks (playlist_id, track_id, position) VALUES (?1, ?2, ?3)",
            params![playlist_id.to_string(), track_id.to_string(), position],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn get_playlist_track_counts(&self) -> Result<HashMap<Uuid, usize>, LibraryError> {
        // Join through tracks so a stale playlist row for a track that no
        // longer exists cannot make the badge disagree with the playable rows.
        let mut stmt = self.conn.prepare(
            "SELECT pt.playlist_id, COUNT(*) FROM playlist_tracks pt \
             JOIN tracks t ON t.id = pt.track_id GROUP BY pt.playlist_id"
        )?;
        let rows = stmt.query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
        })?;
        let mut counts = HashMap::new();
        for row in rows {
            let (id, count) = row?;
            counts.insert(Uuid::parse_str(&id)?, count.max(0) as usize);
        }
        Ok(counts)
    }

    pub fn remove_track_from_playlist_by_track_id(
        &self,
        playlist_id: Uuid,
        track_id: Uuid,
    ) -> Result<(), LibraryError> {
        let position: Option<i32> = self.conn.query_row(
            "SELECT position FROM playlist_tracks WHERE playlist_id = ?1 AND track_id = ?2 \
             ORDER BY position ASC, id ASC LIMIT 1",
            params![playlist_id.to_string(), track_id.to_string()],
            |row| row.get(0),
        ).optional()?;
        match position {
            Some(position) => self.remove_track_from_playlist(playlist_id, position),
            None => Err(LibraryError::Validation("Track is not in this playlist".into())),
        }
    }

    /// Move one playlist entry by track identity. Returns false when the entry
    /// is already at the requested edge, so callers can leave the playlist
    /// untouched instead of surfacing an error.
    pub fn move_playlist_track_by_track_id(
        &self,
        playlist_id: Uuid,
        track_id: Uuid,
        offset: i32,
    ) -> Result<bool, LibraryError> {
        if offset == 0 {
            return Ok(false);
        }
        let position: Option<i32> = self.conn.query_row(
            "SELECT position FROM playlist_tracks WHERE playlist_id = ?1 AND track_id = ?2 \
             ORDER BY position ASC, id ASC LIMIT 1",
            params![playlist_id.to_string(), track_id.to_string()],
            |row| row.get(0),
        ).optional()?;
        let Some(position) = position else {
            return Ok(false);
        };
        let count: i32 = self.conn.query_row(
            "SELECT COUNT(*) FROM playlist_tracks WHERE playlist_id = ?1",
            [playlist_id.to_string()],
            |row| row.get(0),
        )?;
        let target = position + offset;
        if target < 0 || target >= count {
            return Ok(false);
        }
        self.move_track_in_playlist(playlist_id, position, target)?;
        Ok(true)
    }

    pub fn get_playlist_tracks(&self, playlist_id: Uuid) -> Result<Vec<Track>, LibraryError> {
        let mut stmt = self.conn.prepare(
            "SELECT track_id FROM playlist_tracks WHERE playlist_id = ?1 ORDER BY position ASC, id ASC"
        )?;
        let rows = stmt.query_map([playlist_id.to_string()], |row| row.get::<_, String>(0))?;
        let mut ordered_ids = Vec::new();
        for row in rows {
            ordered_ids.push(Uuid::parse_str(&row?)?);
        }

        let tracks = self.get_all_tracks()?;
        Ok(ordered_ids.into_iter().filter_map(|id| {
            tracks.iter().find(|track| track.id == id).cloned()
        }).collect())
    }

    /// Move a playlist entry to a new zero-based position without changing
    /// its track identity or disturbing the relative order of other entries.
    pub fn move_track_in_playlist(
        &self,
        playlist_id: Uuid,
        from_position: i32,
        to_position: i32,
    ) -> Result<(), LibraryError> {
        if from_position < 0 || to_position < 0 {
            return Err(LibraryError::Validation("Playlist positions cannot be negative".into()));
        }

        let tx = self.conn.unchecked_transaction()?;
        let mut stmt = tx.prepare(
            "SELECT id FROM playlist_tracks WHERE playlist_id = ?1 ORDER BY position ASC, id ASC"
        )?;
        let rows = stmt.query_map([playlist_id.to_string()], |row| row.get::<_, i64>(0))?;
        let mut entry_ids = Vec::new();
        for row in rows {
            entry_ids.push(row?);
        }
        drop(stmt);

        let from = from_position as usize;
        let to = to_position as usize;
        if from >= entry_ids.len() || to >= entry_ids.len() {
            return Err(LibraryError::Validation("Playlist position is out of range".into()));
        }

        let moved = entry_ids.remove(from);
        entry_ids.insert(to, moved);
        for (position, entry_id) in entry_ids.iter().enumerate() {
            tx.execute(
                "UPDATE playlist_tracks SET position = ?1 WHERE id = ?2",
                params![position as i32, entry_id],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn remove_track_from_playlist(&self, playlist_id: Uuid, position: i32) -> Result<(), LibraryError> {
        let tx = self.conn.unchecked_transaction()?;
        tx.execute(
            "DELETE FROM playlist_tracks WHERE playlist_id = ?1 AND position = ?2",
            params![playlist_id.to_string(), position],
        )?;
        tx.execute(
            "UPDATE playlist_tracks SET position = position - 1 WHERE playlist_id = ?1 AND position > ?2",
            params![playlist_id.to_string(), position],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn save_queue(&self, entries: &[QueueEntry]) -> Result<(), LibraryError> {
        let tx = self.conn.unchecked_transaction()?;
        tx.execute("DELETE FROM persistent_queue", [])?;
        {
            let mut stmt = tx.prepare("INSERT INTO persistent_queue (queue_entry_id, track_id, position) VALUES (?1, ?2, ?3)")?;
            for entry in entries {
                stmt.execute(params![entry.queue_entry_id.to_string(), entry.track_id.to_string(), entry.position])?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    pub fn get_queue(&self) -> Result<Vec<QueueEntry>, LibraryError> {
        let mut stmt = self.conn.prepare("SELECT queue_entry_id, track_id, position FROM persistent_queue ORDER BY position ASC, queue_entry_id ASC")?;
        let rows = stmt.query_map([], |row| {
            let qid: String = row.get(0)?;
            let tid: String = row.get(1)?;
            let pos: i32 = row.get(2)?;
            Ok((qid, tid, pos))
        })?;
        let mut queue = Vec::new();
        for row in rows {
            let (qid, tid, pos) = row?;
            let queue_entry_id = Uuid::parse_str(&qid)?;
            let track_id = Uuid::parse_str(&tid)?;
            queue.push(QueueEntry {
                queue_entry_id,
                track_id,
                position: pos,
            });
        }
        Ok(queue)
    }

    pub fn set_state_value(&self, key: &str, value: &str) -> Result<(), LibraryError> {
        self.conn.execute(
            "INSERT INTO playback_state_persistence (key, value) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![key, value],
        )?;
        Ok(())
    }

    pub fn get_state_value(&self, key: &str) -> Result<Option<String>, LibraryError> {
        let mut stmt = self.conn.prepare("SELECT value FROM playback_state_persistence WHERE key = ?1")?;
        let mut rows = stmt.query(params![key])?;
        if let Some(row) = rows.next()? {
            Ok(Some(row.get(0)?))
        } else {
            Ok(None)
        }
    }
}

#[cfg(test)]
mod migration_tests {
    use super::*;


    #[test]
    fn imported_profiles_persist_separately_and_can_be_replaced_or_removed() {
        let db = LibraryDatabase::new(":memory:").unwrap();
        let id = db.save_imported_profile("Spotify", Some("Listener"), Some("listener"), r#"{"saved_tracks":[1]}"#).unwrap();
        assert_eq!(db.get_imported_profile_payload(id).unwrap().as_deref(), Some(r#"{"saved_tracks":[1]}"#));
        let updated = db.save_imported_profile("Spotify", Some("Listener Two"), Some("listener"), r#"{"saved_tracks":[1,2]}"#).unwrap();
        assert_eq!(id, updated, "re-import should update the same provider profile");
        assert_eq!(db.get_imported_profiles().unwrap()[0].display_name.as_deref(), Some("Listener Two"));
        assert_eq!(db.get_all_tracks().unwrap().len(), 0, "imported data must not pollute the local library");
        db.delete_imported_profile(id).unwrap();
        assert!(db.get_imported_profiles().unwrap().is_empty());
    }
    #[test]
    fn anonymous_profile_imports_remain_distinct() {
        let db = LibraryDatabase::new(":memory:").unwrap();
        let first = db.save_imported_profile("Spotify", Some("Listener"), None, r#"{"saved_tracks":[1]}"#).unwrap();
        let second = db.save_imported_profile("Spotify", Some("Listener"), None, r#"{"saved_tracks":[2]}"#).unwrap();
        assert_ne!(first, second, "imports without a stable username must not collapse into one profile");
        assert_eq!(db.get_imported_profiles().unwrap().len(), 2);
        assert_eq!(db.get_imported_profile_payload(first).unwrap().as_deref(), Some(r#"{"saved_tracks":[1]}"#));
        assert_eq!(db.get_imported_profile_payload(second).unwrap().as_deref(), Some(r#"{"saved_tracks":[2]}"#));
    }

    #[test]
    fn playlist_covers_round_trip_without_touching_playlist_contents() {
        let db = LibraryDatabase::new(":memory:").unwrap();
        let playlist_id = db.create_playlist("Night drive", None).unwrap();

        db.set_playlist_artwork(playlist_id, Some("/tmp/cover.png")).unwrap();
        let playlists = db.get_playlists().unwrap();
        assert_eq!(playlists.len(), 1);
        assert_eq!(playlists[0].name, "Night drive");
        assert_eq!(playlists[0].artwork_path.as_deref(), Some("/tmp/cover.png"));

        // Clearing the cover keeps the playlist and its ordering untouched.
        db.set_playlist_artwork(playlist_id, None).unwrap();
        let playlists = db.get_playlists().unwrap();
        assert_eq!(playlists[0].artwork_path, None);
        assert_eq!(playlists[0].name, "Night drive");
        assert_eq!(db.get_playlist_tracks(playlist_id).unwrap().len(), 0);
    }

    #[test]
    fn playlist_cover_update_rejects_unknown_playlists() {
        let db = LibraryDatabase::new(":memory:").unwrap();
        let error = db.set_playlist_artwork(Uuid::new_v4(), Some("/tmp/cover.png")).unwrap_err();
        assert!(error.to_string().contains("Playlist not found"));
    }

    #[test]
    fn saved_tracks_playlists_and_queue_persist_and_remove_cleanly_after_restart() {
        use raptor_core::models::{
            AudioSourceKind, PlaybackAccess, PlaybackSource, PlaybackTarget, ProviderTrackRecord,
        };
        let path = std::env::temp_dir().join(format!("raptor-library-restart-{}.db", Uuid::new_v4()));
        let track = UnifiedTrack::from_provider(
            ProviderTrackRecord {
                source: AudioSourceKind::SoundCloud,
                source_track_id: "restart-track-1".into(),
                title: "Restart Song".into(),
                artists: vec!["Restart Artist".into()],
                album: Some("Restart Album".into()),
                artwork_url: Some("https://i1.sndcdn.com/artworks-restart.jpg".into()),
                duration_secs: Some(183),
                isrc: None,
            },
            PlaybackAccess::DirectStream,
            PlaybackTarget::Native(PlaybackSource::RemoteStream {
                provider_id: "soundcloud".into(),
                provider_track_id: "restart-track-1".into(),
            }),
        );
        let playlist_id;
        let entry_id = Uuid::new_v4();
        {
            let db = LibraryDatabase::new(&path).unwrap();
            db.upsert_unified_track(&track).unwrap();
            playlist_id = db.create_playlist("Restart Mix", Some("saved for later")).unwrap();
            db.add_track_to_playlist(playlist_id, track.id).unwrap();
            db.rename_playlist(playlist_id, "Renamed Restart Mix").unwrap();
            db.save_queue(&[QueueEntry {
                queue_entry_id: entry_id,
                track_id: track.id,
                position: 0,
            }]).unwrap();
        }

        // Reopen the database as a fresh process would.
        let reopened = LibraryDatabase::new(&path).unwrap();
        let saved = reopened.get_all_unified_tracks().unwrap();
        assert_eq!(saved.len(), 1);
        assert_eq!(saved[0].title, "Restart Song");
        assert_eq!(saved[0].artwork_url.as_deref(), Some("https://i1.sndcdn.com/artworks-restart.jpg"));
        assert_eq!(saved[0].access, PlaybackAccess::DirectStream);
        let playlists = reopened.get_playlists().unwrap();
        assert_eq!(playlists.len(), 1);
        assert_eq!(playlists[0].name, "Renamed Restart Mix");
        assert_eq!(reopened.get_playlist_tracks(playlist_id).unwrap().len(), 1);
        let queue = reopened.get_queue().unwrap();
        assert_eq!(queue.len(), 1);
        assert_eq!(queue[0].track_id, track.id);

        assert!(reopened.remove_unified_track(track.id).unwrap());
        assert!(reopened.get_all_unified_tracks().unwrap().is_empty());
        assert!(reopened.get_playlist_tracks(playlist_id).unwrap().is_empty());
        assert!(reopened.get_queue().unwrap().is_empty());
        assert!(!reopened.remove_unified_track(track.id).unwrap());
        drop(reopened);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn fresh_database_applies_all_migrations_and_creates_track_indexes() {
        let db = LibraryDatabase::new(":memory:")
            .expect("a fresh in-memory library database should initialize");

        let version: i32 = db.conn.query_row(
            "SELECT COALESCE(MAX(version), 0) FROM schema_migrations",
            [],
            |row| row.get(0),
        ).expect("migration version should be readable");
        assert_eq!(version, 6, "fresh database should reach schema version 6");

        let index_count: i64 = db.conn.query_row(
            "SELECT COUNT(*) FROM sqlite_master
             WHERE type = 'index'
               AND name IN ('idx_tracks_local', 'idx_tracks_remote')",
            [],
            |row| row.get(0),
        ).expect("track indexes should be queryable");
        assert_eq!(index_count, 2, "both partial unique indexes should exist");

        let playlist_index: i64 = db.conn.query_row(
            "SELECT COUNT(*) FROM sqlite_master
             WHERE type = 'index' AND name = 'idx_playlist_tracks_playlist'",
            [],
            |row| row.get(0),
        ).expect("playlist index should be queryable");
        assert_eq!(playlist_index, 1, "playlist counts should have an index");
    }
}
