use raptor_core::models::{PlaybackSource, Track};
use raptor_library::LibraryDatabase;
use uuid::Uuid;

/// A remote track carrying a direct stream URL (what a connector resolve
/// produces) should persist and round-trip through the library as a remote
/// source, so it can be queued and played like any other track.
#[test]
fn remote_url_track_round_trips() {
    let db_path =
        std::env::temp_dir().join(format!("raptor_remote_rt_{}.db", Uuid::new_v4()));
    let _ = std::fs::remove_file(&db_path);
    let mut db = LibraryDatabase::new(&db_path).expect("open db");

    let track = Track {
        id: Uuid::new_v4(),
        title: "Remote Track".into(),
        artist: "Remote Artist".into(),
        album: Some("Remote Album".into()),
        duration_secs: Some(123),
        source: PlaybackSource::RemoteStream {
            provider_id: "url".into(),
            provider_track_id: "https://example.com/stream.wav".into(),
        },
    };
    db.upsert_track(&track).expect("upsert remote");

    let all = db.get_all_tracks().expect("get all");
    let found = all.iter().find(|t| t.id == track.id).expect("track present");
    match &found.source {
        PlaybackSource::RemoteStream {
            provider_id,
            provider_track_id,
        } => {
            assert_eq!(provider_id, "url");
            assert_eq!(provider_track_id, "https://example.com/stream.wav");
        }
        other => panic!("expected remote source, got {other:?}"),
    }
    assert_eq!(found.title, "Remote Track");
    assert_eq!(found.duration_secs, Some(123));

    // Queueing the remote track and reading it back should preserve it.
    let entry = raptor_library::QueueEntry {
        queue_entry_id: Uuid::new_v4(),
        track_id: track.id,
        position: 0,
    };
    let mut queue = vec![entry];
    // Give it a valid position and persist.
    queue[0].position = 0;
    db.save_queue(&queue).expect("save queue");
    let queued = db.get_queue().expect("get queue");
    assert_eq!(queued.len(), 1);
    assert_eq!(queued[0].track_id, track.id);

    let _ = std::fs::remove_file(&db_path);
}