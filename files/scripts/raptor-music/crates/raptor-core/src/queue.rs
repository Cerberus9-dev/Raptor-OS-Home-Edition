//! Queue manager: next/previous navigation, natural end, and failed-row
//! skipping for the playback queue.
//!
//! The desktop stores the user's queue rows in the library database and keeps
//! the visible order. This type owns the playback policy on top of that list:
//! which row plays after a track ends, which row the Next and Previous buttons
//! choose, and how a failed row is skipped without freezing playback. It is
//! pure logic with no storage or UI dependencies.

/// The next step chosen by the queue manager.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum QueueAction {
    /// Play the queue row at this index.
    Play(usize),
    /// The music queue is exhausted; fetch and append a radio refill.
    Radio,
    /// Nothing else should start.
    Finished,
}

/// Playback policy for an ordered queue.
#[derive(Debug, Clone)]
pub struct QueueManager {
    len: usize,
    cursor: Option<usize>,
    /// Rows that failed in this run. They are skipped by automatic advances
    /// and by Next/Previous.
    failed: Vec<bool>,
}

impl QueueManager {
    /// Build a manager over `len` queue rows. `cursor` is the currently
    /// playing row index, or `None` when playback is not on a queue row.
    pub fn new(len: usize, cursor: Option<usize>) -> Self {
        Self {
            len,
            cursor: cursor.filter(|index| *index < len),
            failed: vec![false; len],
        }
    }

    /// Mark a row as failed. A failed row is skipped by automatic advances
    /// and by manual Next/Previous.
    pub fn mark_failed(&mut self, index: usize) {
        if let Some(slot) = self.failed.get_mut(index) {
            *slot = true;
        }
    }

    fn is_failed(&self, index: usize) -> bool {
        self.failed.get(index).copied().unwrap_or(false)
    }

    fn first_playable(&self) -> Option<usize> {
        (0..self.len).find(|index| !self.is_failed(*index))
    }

    /// Next playable row after `from`, without wrapping past the end.
    fn step_from(&self, from: usize) -> Option<usize> {
        (from.saturating_add(1)..self.len).find(|index| !self.is_failed(*index))
    }

    /// The row the Next button should play. It is the next playable row and
    /// does not wrap past the end.
    pub fn next_manual(&mut self) -> Option<usize> {
        let target = match self.cursor {
            Some(cursor) => self.step_from(cursor),
            None => self.first_playable(),
        }?;
        self.cursor = Some(target);
        Some(target)
    }

    /// The row the Previous button should play: the playable row before the
    /// current one. It does not wrap past the start.
    pub fn previous_manual(&mut self) -> Option<usize> {
        let cursor = self.cursor?;
        let target = (0..cursor).rev().find(|index| !self.is_failed(*index))?;
        self.cursor = Some(target);
        Some(target)
    }

    /// Decide what follows the natural end of the current row.
    pub fn on_natural_end(&mut self, is_podcast: bool) -> QueueAction {
        let Some(cursor) = self.cursor else {
            return QueueAction::Finished;
        };
        if let Some(next) = self.step_from(cursor) {
            self.cursor = Some(next);
            QueueAction::Play(next)
        } else if is_podcast {
            QueueAction::Finished
        } else {
            QueueAction::Radio
        }
    }

    /// Decide what follows when the current row fails to play. The failed row
    /// is remembered so a queue of failing tracks walks each row once and then
    /// stops instead of looping forever. Failed tracks never start a radio
    /// refill.
    pub fn on_failed(&mut self, index: usize) -> QueueAction {
        self.mark_failed(index);
        let cursor = self.cursor.unwrap_or(index);
        match self.step_from(cursor) {
            Some(next) => {
                self.cursor = Some(next);
                QueueAction::Play(next)
            }
            None => QueueAction::Finished,
        }
    }
}
