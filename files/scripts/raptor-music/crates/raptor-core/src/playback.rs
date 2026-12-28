//! Pure queue decisions shared by the desktop player.
//!
//! These functions deliberately contain no database, network or UI types.
//! That keeps the two playback paths that were easiest to break, replacing a
//! queue for an album/podcast and advancing at natural end of track, in pure
//! functions.

use uuid::Uuid;

/// The ordered queue produced by replacing the current one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QueuePlan {
    /// Track ids in the exact order they should be saved to the queue.
    pub order: Vec<Uuid>,
    /// Index inside `order` that playback starts from.
    pub start_position: usize,
}

impl QueuePlan {
    /// The track that starts playing after the replacement.
    pub fn start_track_id(&self) -> Option<Uuid> {
        self.order.get(self.start_position).copied()
    }
}

/// Plan a queue replacement. An empty collection cannot be played; a start
/// index outside the collection is clamped to its last track, which is what a
/// podcast row or album row should do rather than starting nothing.
pub fn plan_queue_replacement(track_ids: &[Uuid], requested_start: usize) -> Option<QueuePlan> {
    if track_ids.is_empty() {
        return None;
    }
    let start_position = requested_start.min(track_ids.len() - 1);
    Some(QueuePlan {
        order: track_ids.to_vec(),
        start_position,
    })
}

/// What the player should do when the current track reaches its natural end.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum QueueAdvance {
    /// Play the queue row at this index.
    Next(usize),
    /// The queue is exhausted; fetch and append a radio refill.
    Radio,
    /// Stop without starting anything else.
    Finished,
}

/// Decide the next action at natural end of track, without touching the
/// database or the network. `current_index` is `None` when the session's row
/// is no longer in the queue.
pub fn decide_queue_advance(
    queue_len: usize,
    current_index: Option<usize>,
    autoplay: bool,
    manual_stop: bool,
    is_podcast: bool,
) -> QueueAdvance {
    if manual_stop || !autoplay {
        return QueueAdvance::Finished;
    }
    let Some(current_index) = current_index else {
        return QueueAdvance::Finished;
    };
    if current_index + 1 < queue_len {
        return QueueAdvance::Next(current_index + 1);
    }
    // Podcasts run as an ordered show, not as a music radio station. When the
    // last loaded episode ends, the show is finished.
    if is_podcast {
        QueueAdvance::Finished
    } else {
        QueueAdvance::Radio
    }
}

/// Next queue index from `current`, honoring the transport's behavior:
/// - `None`/negative current (nothing selected) starts at 0.
/// - If `wrap` is false, past the last index yields `None` (caller stops/keeps
///   the current track); if true, it wraps to 0.
pub fn next_index(len: usize, current: Option<usize>, wrap: bool) -> Option<usize> {
    if len == 0 {
        return None;
    }
    let base = current?;
    let candidate = base + 1;
    if candidate < len {
        Some(candidate)
    } else if wrap {
        Some(0)
    } else {
        None
    }
}

/// Previous queue index from `current`. If `current` is `None`/negative the
/// queue has no anchor; with `restart_current` the caller should restart the
/// playing track instead of moving. A negative result means "no previous row".
/// `restart_window_secs` models the common "press previous within the first N
/// seconds of a track -> restart it" behavior: the pure part here only
/// decides the index, so the caller passes the effective current index
/// (the current one when restarting).
pub fn previous_index(len: usize, current: Option<usize>) -> Option<usize> {
    if len == 0 {
        return None;
    }
    let base = current?;
    if base == 0 {
        Some(0)
    } else {
        Some(base - 1)
    }
}

/// What a "previous" press should do, given how far into the current track the
/// user is and the restart window. Returns the index to play, or `None` when
/// the action is a no-op (empty queue). When within the restart window the
/// caller replays the current index; otherwise it moves to the previous row
/// (clamping to 0 on the first row).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PreviousAction {
    RestartCurrent,
    PlayPrevious(usize),
}

pub fn decide_previous(
    len: usize,
    current: Option<usize>,
    position_secs: f64,
    restart_window_secs: f64,
) -> Option<PreviousAction> {
    if len == 0 {
        return None;
    }
    match current {
        None => Some(PreviousAction::PlayPrevious(0)),
        Some(0) => Some(PreviousAction::RestartCurrent),
        Some(_) if position_secs < restart_window_secs => Some(PreviousAction::RestartCurrent),
        Some(index) => Some(PreviousAction::PlayPrevious(index - 1)),
    }
}

/// Queue positions for tracks appended by an end-of-queue radio refill.
/// The base is the highest stored position, not the row count: a queue can
/// contain gaps after a failed upsert, and using its length would insert new
/// rows before the existing tail. `None` means the queue is empty.
pub fn radio_append_positions(last_position: Option<i32>, new_tracks: usize) -> Vec<i32> {
    let start = last_position.map_or(0, |position| position.saturating_add(1));
    (0..new_tracks)
        .map(|offset| start.saturating_add(offset as i32))
        .collect()
}
