//! Pure queue decisions shared by the desktop player.
//!
//! These functions deliberately contain no database, network or UI types.
//! That keeps the two playback paths that were easiest to break — replacing a
//! queue for an album/podcast and advancing at natural end of track — covered
//! by fast headless tests.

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
        Some(index) if position_secs < restart_window_secs => Some(PreviousAction::RestartCurrent),
        Some(index) => Some(PreviousAction::PlayPrevious(index - 1)),
    }
}

#[cfg(test)]
mod navigation_tests {
    use super::*;

    #[test]
    fn next_advances_and_stops_at_the_end_without_wrap() {
        assert_eq!(next_index(5, Some(0), false), Some(1));
        assert_eq!(next_index(5, Some(3), false), Some(4));
        assert_eq!(next_index(5, Some(4), false), None);
    }

    #[test]
    fn next_wraps_when_asked() {
        assert_eq!(next_index(5, Some(4), true), Some(0));
    }

    #[test]
    fn next_on_empty_or_no_anchor_is_none() {
        assert_eq!(next_index(0, Some(0), false), None);
        assert_eq!(next_index(5, None, false), None);
    }

    #[test]
    fn previous_steps_back_and_clamps_on_the_first_row() {
        assert_eq!(previous_index(5, Some(3)), Some(2));
        assert_eq!(previous_index(5, Some(0)), Some(0));
        assert_eq!(previous_index(0, Some(0)), None);
        assert_eq!(previous_index(5, None), None);
    }

    #[test]
    fn previous_restarts_within_the_window_and_moves_otherwise() {
        assert_eq!(
            decide_previous(5, Some(2), 2.0, 3.0),
            Some(PreviousAction::RestartCurrent)
        );
        assert_eq!(
            decide_previous(5, Some(2), 4.0, 3.0),
            Some(PreviousAction::PlayPrevious(1))
        );
        // First row always restarts (there is nothing before it).
        assert_eq!(
            decide_previous(5, Some(0), 100.0, 3.0),
            Some(PreviousAction::RestartCurrent)
        );
        assert_eq!(decide_previous(0, Some(0), 0.0, 3.0), None);
        assert_eq!(
            decide_previous(5, None, 0.0, 3.0),
            Some(PreviousAction::PlayPrevious(0))
        );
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

#[cfg(test)]
mod tests {
    use super::*;

    fn ids(count: usize) -> Vec<Uuid> {
        (0..count).map(|_| Uuid::new_v4()).collect()
    }

    #[test]
    fn queue_replacement_keeps_the_whole_ordered_collection() {
        let track_ids = ids(5);
        let plan = plan_queue_replacement(&track_ids, 0).expect("non-empty queue");

        assert_eq!(plan.order, track_ids);
        assert_eq!(plan.start_position, 0);
        assert_eq!(plan.start_track_id(), Some(track_ids[0]));
    }

    #[test]
    fn queue_replacement_starts_a_podcast_at_the_tapped_episode() {
        let track_ids = ids(6);
        let plan = plan_queue_replacement(&track_ids, 3).expect("non-empty queue");

        assert_eq!(plan.order, track_ids);
        assert_eq!(plan.start_position, 3);
        assert_eq!(plan.start_track_id(), Some(track_ids[3]));
        // Later episodes stay behind the tapped one so the show continues in
        // feed order after it.
        assert_eq!(plan.order[4], track_ids[4]);
        assert_eq!(plan.order[5], track_ids[5]);
    }

    #[test]
    fn a_replaced_podcast_queue_advances_through_later_episodes_and_finishes() {
        let track_ids = ids(4);
        let plan = plan_queue_replacement(&track_ids, 1).expect("non-empty queue");
        let mut current = plan.start_position;

        assert_eq!(
            decide_queue_advance(plan.order.len(), Some(current), true, false, true),
            QueueAdvance::Next(2)
        );
        current = 2;
        assert_eq!(
            decide_queue_advance(plan.order.len(), Some(current), true, false, true),
            QueueAdvance::Next(3)
        );
        current = 3;
        assert_eq!(
            decide_queue_advance(plan.order.len(), Some(current), true, false, true),
            QueueAdvance::Finished
        );
    }

    #[test]
    fn radio_tracks_are_appended_after_the_existing_queue() {
        assert_eq!(radio_append_positions(None, 2), vec![0, 1]);
        assert_eq!(radio_append_positions(Some(1), 2), vec![2, 3]);
        // A failed upsert can leave [0, 3] in the queue. The next row must be
        // 4, not 2, or ORDER BY position would put radio before the old tail.
        assert_eq!(radio_append_positions(Some(3), 2), vec![4, 5]);
        assert!(radio_append_positions(Some(10), 0).is_empty());
    }

    #[test]
    fn a_replaced_music_queue_requests_radio_after_its_last_track() {
        let track_ids = ids(2);
        let plan = plan_queue_replacement(&track_ids, 1).expect("non-empty queue");

        assert_eq!(
            decide_queue_advance(plan.order.len(), Some(1), true, false, false),
            QueueAdvance::Radio
        );
    }

    #[test]
    fn queue_replacement_clamps_an_out_of_range_start() {
        let track_ids = ids(2);
        let plan = plan_queue_replacement(&track_ids, 99).expect("non-empty queue");

        assert_eq!(plan.start_position, 1);
        assert_eq!(plan.start_track_id(), Some(track_ids[1]));
    }

    #[test]
    fn empty_queue_replacement_is_not_playable() {
        assert_eq!(plan_queue_replacement(&[], 0), None);
    }

    #[test]
    fn natural_end_advances_to_the_next_queue_row() {
        assert_eq!(
            decide_queue_advance(4, Some(1), true, false, false),
            QueueAdvance::Next(2)
        );
    }

    #[test]
    fn natural_end_of_music_queue_requests_radio() {
        assert_eq!(
            decide_queue_advance(3, Some(2), true, false, false),
            QueueAdvance::Radio
        );
    }

    #[test]
    fn natural_end_of_podcast_queue_finishes_without_music_radio() {
        assert_eq!(
            decide_queue_advance(3, Some(2), true, false, true),
            QueueAdvance::Finished
        );
    }

    #[test]
    fn autoplay_off_or_manual_stop_never_advances() {
        assert_eq!(
            decide_queue_advance(3, Some(0), false, false, false),
            QueueAdvance::Finished
        );
        assert_eq!(
            decide_queue_advance(3, Some(0), true, true, false),
            QueueAdvance::Finished
        );
    }

    #[test]
    fn a_missing_current_row_does_not_start_an_unknown_queue_item() {
        assert_eq!(
            decide_queue_advance(3, None, true, false, false),
            QueueAdvance::Finished
        );
    }

    #[test]
    fn a_single_song_queue_requests_radio_at_its_end() {
        assert_eq!(
            decide_queue_advance(1, Some(0), true, false, false),
            QueueAdvance::Radio
        );
    }
}
