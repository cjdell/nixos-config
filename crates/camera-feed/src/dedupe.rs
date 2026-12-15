//! Whether a detection has already been handled, and whether it is too soon to post another of
//! the same thing. Kept out of `Chain` because it is not a fact a health page needs to show: it is
//! the mechanism that stops one detection becoming two messages.
//!
//! Two separate questions, deliberately. `seen_event` is exact — Frigate's event ids are unique, so
//! an id already handled is handled. `cooled` is a judgement about a *camera and label* pair, and
//! it is the debounce the Home Assistant automation never had: without it, a person walking past the
//! rack six times in a minute produced six messages.


use std::collections::{HashMap, HashSet, VecDeque};

/// The maximum number of event ids kept for dedupe.  Frigate's ids are per-detection, and a day of
/// detections on this fleet is a few hundred; 4000 is a week of headroom and a bounded memory
/// claim, which is the whole reason the deque exists next to the set.
const SEEN_CAP: usize = 4000;


pub struct Deduper {
    seen: HashSet<String>,
    order: VecDeque<String>,
    last: HashMap<String, u64>,
}

impl Deduper {
    pub fn new() -> Deduper {
        Deduper {
            seen: HashSet::new(),
            order: VecDeque::new(),
            last: HashMap::new(),
        }
    }

    /// Has this event id already been handled?  Ids are never reused, so this is exact; the cap
    /// only drops entries older than a week of detections.
    pub fn seen_event(&mut self, id: &str) -> bool {
        if self.seen.contains(id) {
            return true;
        }
        self.seen.insert(id.to_string());
        self.order.push_back(id.to_string());
        while self.order.len() > SEEN_CAP {
            if let Some(old) = self.order.pop_front() {
                self.seen.remove(&old);
            }
        }
        false
    }

    /// `true` when this camera+label combination is inside its cooldown window.  A detection that
    /// is new *and* cooled down is not posted: this is the debounce the Home Assistant automation
    /// never had, and the reason the channel did not become a scroll of the same person walking
    /// past the rack six times.
    pub fn cooled(&mut self, camera: &str, label: &str, window_s: u64) -> bool {
        let key = format!("{camera}/{label}");
        let now = common_ctime::now_unix();
        if let Some(t) = self.last.get(&key) {
            if now.saturating_sub(*t) < window_s {
                return true;
            }
        }
        self.last.insert(key, now);
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dedupe_is_exact_and_bounded() {
        let mut d = Deduper::new();
        assert!(!d.seen_event("x"));
        assert!(d.seen_event("x"));
        for i in 0..SEEN_CAP + 10 {
            d.seen_event(&format!("e{i}"));
        }
        assert!(d.seen.len() <= SEEN_CAP, "the set is bounded by the cap");
    }

    #[test]
    fn cooldown_blocks_the_second_of_the_same_detection() {
        let mut d = Deduper::new();
        assert!(!d.cooled("workshop", "person", 120));
        assert!(d.cooled("workshop", "person", 120));
        assert!(
            !d.cooled("rack_corridor", "person", 120),
            "a different camera is a different alert"
        );
    }
}
