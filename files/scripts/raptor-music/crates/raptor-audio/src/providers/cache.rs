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

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn cached_pages_avoid_a_second_loader_call_within_the_ttl() {
        let cache = PageCache::new(Duration::from_secs(30), 4);
        let calls = AtomicUsize::new(0);
        let load = |calls: &AtomicUsize| {
            cache.get_or_load("same-key", || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(ProviderSearchPage::default())
            })
        };
        assert!(load(&calls).is_ok());
        assert!(load(&calls).is_ok());
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn simultaneous_requests_for_one_key_share_a_single_flight() {
        let cache = Arc::new(PageCache::new(Duration::from_secs(30), 4));
        let calls = Arc::new(AtomicUsize::new(0));
        let mut handles = Vec::new();
        for _ in 0..4 {
            let cache = Arc::clone(&cache);
            let calls = Arc::clone(&calls);
            handles.push(std::thread::spawn(move || {
                cache.get_or_load("shared-key", || {
                    calls.fetch_add(1, Ordering::SeqCst);
                    std::thread::sleep(Duration::from_millis(80));
                    Ok(ProviderSearchPage::default())
                })
            }));
        }
        for handle in handles {
            assert!(handle.join().unwrap().is_ok());
        }
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn failures_are_not_cached_and_expired_pages_are_refetched() {
        let cache = PageCache::new(Duration::from_millis(20), 2);
        assert!(cache.get_or_load("retry-key", || Err("temporary failure".into())).is_err());
        assert!(cache
            .get_or_load("retry-key", || Ok(ProviderSearchPage::default()))
            .is_ok());
        std::thread::sleep(Duration::from_millis(35));
        let calls = AtomicUsize::new(0);
        assert!(cache
            .get_or_load("retry-key", || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(ProviderSearchPage::default())
            })
            .is_ok());
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn cache_entry_count_is_bounded() {
        let cache = PageCache::new(Duration::from_secs(30), 2);
        for key in ["a", "b", "c"] {
            assert!(cache.get_or_load(key, || Ok(ProviderSearchPage::default())).is_ok());
        }
        assert!(cache.state.lock().unwrap().entries.len() <= 2);
        assert!(!cache.state.lock().unwrap().entries.contains_key("a"));
    }
}
