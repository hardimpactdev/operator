//! Restarts a helper (operator-native, operator-stt) that stops on its own: after 0.5, 2 and 5 s.
//! A fourth stop within a minute gives up until Retry (`retry_worker`), so a helper that crashes
//! at startup cannot loop. React reloads the model on `restarted`; see main.rs.
use std::{
    collections::{HashMap, VecDeque},
    sync::Mutex,
    time::{Duration, Instant},
};

pub const WINDOW: Duration = Duration::from_secs(60);
pub const BACKOFF: [Duration; 3] = [Duration::from_millis(500), Duration::from_secs(2), Duration::from_secs(5)];

#[derive(Debug, PartialEq)]
pub enum Decision {
    Restart(Duration),
    GiveUp,
}

#[derive(Default)]
pub struct Slot {
    exits: VecDeque<Instant>,
    /// A restart is scheduled.
    pub restarting: bool,
    /// Gave up: commands fail until Retry.
    pub failed: bool,
}
impl Slot {
    /// An unexpected stop at `now`.
    pub fn exited(&mut self, now: Instant) -> Decision {
        while self.exits.front().is_some_and(|at| now.duration_since(*at) > WINDOW) {
            self.exits.pop_front();
        }
        self.exits.push_back(now);
        if self.exits.len() > BACKOFF.len() {
            self.failed = true;
            self.restarting = false;
            Decision::GiveUp
        } else {
            self.restarting = true;
            Decision::Restart(BACKOFF[self.exits.len() - 1])
        }
    }
    pub fn reset(&mut self) {
        self.exits.clear();
        self.restarting = false;
        self.failed = false;
    }
}

#[derive(Default)]
pub struct Supervisor(pub Mutex<HashMap<String, Slot>>);
impl Supervisor {
    pub fn with<T>(&self, engine: &str, f: impl FnOnce(&mut Slot) -> T) -> T {
        let mut slots = self.0.lock().unwrap_or_else(|e| e.into_inner());
        f(slots.entry(engine.to_string()).or_default())
    }
}

/// What the user reads when a helper keeps stopping.
pub fn failure_message(engine: &str) -> String {
    let name = if engine == "native" { "The audio helper" } else { "The speech engine" };
    format!("{name} stopped {} times within a minute. Click Retry to start it again.", BACKOFF.len() + 1)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn three_restarts_with_backoff_then_give_up() {
        let start = Instant::now();
        let mut slot = Slot::default();
        assert_eq!(slot.exited(start), Decision::Restart(Duration::from_millis(500)));
        assert!(slot.restarting);
        assert_eq!(slot.exited(start + Duration::from_secs(1)), Decision::Restart(Duration::from_secs(2)));
        assert_eq!(slot.exited(start + Duration::from_secs(4)), Decision::Restart(Duration::from_secs(5)));
        assert_eq!(slot.exited(start + Duration::from_secs(10)), Decision::GiveUp);
        assert!(slot.failed && !slot.restarting);
        slot.reset();
        assert!(!slot.failed);
        assert_eq!(slot.exited(start + Duration::from_secs(11)), Decision::Restart(Duration::from_millis(500)));
    }
    #[test]
    fn stops_older_than_a_minute_are_forgotten() {
        let start = Instant::now();
        let mut slot = Slot::default();
        for i in 0..3 { slot.exited(start + Duration::from_secs(i)); }
        // The first three are more than a minute old: this is a first restart again.
        assert_eq!(slot.exited(start + Duration::from_secs(70)), Decision::Restart(Duration::from_millis(500)));
        assert_eq!(slot.exited(start + Duration::from_secs(71)), Decision::Restart(Duration::from_secs(2)));
    }
    #[test]
    fn slots_are_independent() {
        let supervisor = Supervisor::default();
        let now = Instant::now();
        for _ in 0..4 { supervisor.with("speech", |s| s.exited(now)); }
        assert!(supervisor.with("speech", |s| s.failed));
        assert!(!supervisor.with("native", |s| s.failed));
        assert!(failure_message("native").starts_with("The audio helper"));
    }
}
