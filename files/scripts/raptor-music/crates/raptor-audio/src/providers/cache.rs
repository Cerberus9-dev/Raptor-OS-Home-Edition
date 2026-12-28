//! Small bounded page cache with single-flight request coalescing.
//!
//! Provider catalog searches are relatively expensive (several HTTP or
//! yt-dlp calls), and a user can retype the same query or trigger the same
//! page from two workers at once. This cache keeps a bounded number of
//! successful pages for a short time and makes simultaneous requests for the
//! same key share one network call. Failures are never cached so a temporary
//! provider error can be retried.

use std::collections::{HashMap, VecDeque};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use super::ProviderSearchPage;

#[derive(Clone)]
struct CacheEntry {
    stored_at: Instant,
    page: Arc<ProviderSearchPage>,
}

#[derive(Default)]
struct CacheState {
    entries: HashMap<String, CacheEntry>,
    order: VecDeque<String>,
    flights: HashMap<String, Arc<Flight>>,
}

#[derive(Default)]
struct Flight {
    result: Mutex<Option<Result<Arc<ProviderSearchPage>, String>>>,
    ready: Condvar,
}

/// Bounded, TTL-limited page cache with one in-flight request per key.
pub struct PageCache {
    ttl: Duration,
    capacity: usize,
    state: Mutex<CacheState>,
}

impl PageCache {
    pub fn new(ttl: Duration, capacity: usize) -> Self {
        Self {
            ttl,
            capacity: capacity.max(1),
            state: Mutex::new(CacheState::default()),
        }
    }

    /// Returns a cached page or runs `loader` once for this key. Concurrent
    /// callers for the same key wait for that one loader instead of starting
    /// a duplicate request. Successful pages are cached; errors are returned
    /// to the caller and shared with waiters, but not retained.
    pub fn get_or_load<F>(&self, key: &str, loader: F) -> Result<ProviderSearchPage, String>
    where
        F: FnOnce() -> Result<ProviderSearchPage, String>,
    {
        let flight = {
            let mut state = self.state.lock().unwrap();
            if let Some(entry) = state.entries.get(key) {
                if entry.stored_at.elapsed() < self.ttl {
                    return Ok((*entry.page).clone());
                }
                state.entries.remove(key);
            }
            if let Some(existing) = state.flights.get(key) {
                let existing = Arc::clone(existing);
                drop(state);
                return wait_for_flight(existing);
            }
            let flight = Arc::new(Flight::default());
            state.flights.insert(key.to_string(), Arc::clone(&flight));
            flight
        };

        let result = match catch_unwind(AssertUnwindSafe(loader)) {
            Ok(result) => result,
            Err(_) => Err("provider search worker stopped unexpectedly".to_string()),
        };
        let shared = result.clone().map(Arc::new);
        {
            let mut slot = flight.result.lock().unwrap();
            *slot = Some(shared.clone());
            flight.ready.notify_all();
        }

        let mut state = self.state.lock().unwrap();
        state.flights.remove(key);
        if let Ok(page) = shared {
            if state.entries.len() >= self.capacity && !state.entries.contains_key(key) {
                while state.entries.len() >= self.capacity {
                    let Some(oldest) = state.order.pop_front() else {
                        break;
                    };
                    state.entries.remove(&oldest);
                }
            }
            state.order.retain(|existing| existing != key);
            state.order.push_back(key.to_string());
            state.entries.insert(
                key.to_string(),
                CacheEntry {
                    stored_at: Instant::now(),
                    page,
                },
            );
        }
        result
    }
}

fn wait_for_flight(flight: Arc<Flight>) -> Result<ProviderSearchPage, String> {
    let mut slot = flight.result.lock().unwrap();
    loop {
        if let Some(result) = slot.as_ref() {
            return result.clone().map(|page| (*page).clone());
        }
        slot = flight.ready.wait(slot).unwrap();
    }
}
