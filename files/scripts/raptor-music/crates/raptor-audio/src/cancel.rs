//! Cancellation token shared by the playback engine and the source loaders.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

/// A cloneable flag that tells a background loader to stop. Loaders check it
/// between stages, before network requests, and inside process/read loops.
#[derive(Clone, Default)]
pub struct CancelToken {
    flag: Arc<AtomicBool>,
}

impl CancelToken {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cancel(&self) {
        self.flag.store(true, Ordering::Release);
    }

    pub fn is_cancelled(&self) -> bool {
        self.flag.load(Ordering::Acquire)
    }

    /// Returns a standard cancellation error when the token was cancelled.
    pub fn check(&self) -> Result<(), String> {
        if self.is_cancelled() {
            Err(CANCELLED_MESSAGE.to_string())
        } else {
            Ok(())
        }
    }
}

pub const CANCELLED_MESSAGE: &str = "Playback was cancelled";

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_cancelled_token_is_visible_to_every_clone() {
        let token = CancelToken::new();
        let clone = token.clone();
        assert!(token.check().is_ok());
        clone.cancel();
        assert!(token.is_cancelled());
        assert_eq!(token.check().unwrap_err(), CANCELLED_MESSAGE);
    }
}
